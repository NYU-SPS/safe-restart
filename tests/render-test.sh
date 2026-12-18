#!/bin/bash
# Renders every role into a temp dir and checks the output. No root or systemd needed.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }

for rf in roles/[!_]*.role; do
  role=$(basename "$rf" .role)
  tmp=$(mktemp -d)
  ./install.sh "$role" --root "$tmp" >/dev/null
  SERVICES=""
  # shellcheck source=/dev/null
  . "$rf"
  prev=""
  for svc in $SERVICES; do
    d="$tmp/etc/systemd/system/$svc.service.d"
    [ -f "$d/10-safe-restart.conf" ] || fail "$role: $svc missing 10-safe-restart.conf"
    grep -q '^\[Service\]' "$d/10-safe-restart.conf" || fail "$role: $svc drop-in has no [Service]"
    order="$d/20-safe-restart-order.conf"
    [ -f "$order" ] || fail "$role: $svc missing order drop-in"
    if [ -n "$prev" ]; then
      grep -qx "After=$prev" "$order" || fail "$role: $svc wrong ordering: $(grep After= "$order" || echo none)"
    else
      ! grep -q '^After=' "$order" || fail "$role: first service $svc should have no After="
    fi
    prev="${prev:+$prev }$svc.service"
  done
  # manifest lists exactly the files present
  while IFS= read -r f; do [ -f "$tmp$f" ] || fail "$role: manifest lists missing $f"; done < "$tmp/var/lib/safe-restart/manifest"
  # re-install is idempotent and uninstall cleans up
  ./install.sh "$role" --root "$tmp" >/dev/null
  ./uninstall.sh --root "$tmp" >/dev/null
  left=$(find "$tmp" -type f | wc -l)
  [ "$left" -eq 0 ] || fail "$role: uninstall left $left files"
  rm -rf "$tmp"
  echo "ok  $role ($SERVICES)"
done

# role switch removes stale files
tmp=$(mktemp -d)
./install.sh jenkins-web --root "$tmp" >/dev/null
./install.sh web --root "$tmp" >/dev/null
[ ! -e "$tmp/etc/systemd/system/jenkins.service.d/10-safe-restart.conf" ] || fail "role switch left jenkins files"
rm -rf "$tmp"
echo "ok  role switch cleanup"

# tomcat ships unit + start script, executable
tmp=$(mktemp -d)
./install.sh tomcat --root "$tmp" >/dev/null
[ -f "$tmp/etc/systemd/system/tomcat.service" ] || fail "tomcat.service not shipped"
[ -x "$tmp/usr/local/sbin/safe-restart-tomcat.sh" ] || fail "tomcat start script not executable"
rm -rf "$tmp"
echo "ok  tomcat ships unit"

# oracle-db ships its own unit + stop script, executable
tmp=$(mktemp -d)
./install.sh oracle-db --root "$tmp" >/dev/null
[ -f "$tmp/etc/systemd/system/oracle-db.service" ] || fail "oracle-db.service not shipped"
[ -x "$tmp/usr/local/sbin/safe-restart-oracle.sh" ] || fail "oracle script not executable"
rm -rf "$tmp"
echo "ok  oracle-db ships unit"

# resin ships unit + start/stop script, executable
tmp=$(mktemp -d)
./install.sh resin --root "$tmp" >/dev/null
[ -f "$tmp/etc/systemd/system/resin.service" ] || fail "resin.service not shipped"
[ -x "$tmp/usr/local/sbin/safe-restart-resin.sh" ] || fail "resin script not executable"
rm -rf "$tmp"
echo "ok  resin ships unit"

# --- a shipped unit is never installed over a packaged, hand-written or masked unit,
#     and a refused install changes nothing
for role in oracle-db tomcat resin; do
  for kind in handwritten masked packaged; do
    tmp=$(mktemp -d)
    case $kind in
      handwritten) mkdir -p "$tmp/etc/systemd/system"; printf '[Service]\nExecStart=/bin/true\n' > "$tmp/etc/systemd/system/$role.service" ;;
      masked)      mkdir -p "$tmp/etc/systemd/system"; ln -s /dev/null "$tmp/etc/systemd/system/$role.service" ;;
      packaged)    mkdir -p "$tmp/usr/lib/systemd/system"; printf '[Service]\n' > "$tmp/usr/lib/systemd/system/$role.service" ;;
    esac
    before=$(cd "$tmp" && find . | sort)
    if ./install.sh "$role" --root "$tmp" >/dev/null 2>&1; then fail "$role: installed over a $kind unit"; fi
    [ "$(cd "$tmp" && find . | sort)" = "$before" ] || fail "$role: refused install over $kind unit still changed files"
    rm -rf "$tmp"
  done
done
echo "ok  shipped units never replace packaged/hand-written/masked units"

# --- an ACTIVE shipped unit is never removed (role switch or uninstall); an inactive one is.
#     Fake systemctl: units listed in FAKE_ACTIVE are active.
fakebin=$(mktemp -d)
cat > "$fakebin/systemctl" <<'EOT'
#!/bin/bash
[ "$1" = is-active ] || exit 0
for u in $FAKE_ACTIVE; do [ "$u" = "${!#}" ] && exit 0; done
exit 3
EOT
chmod +x "$fakebin/systemctl"
for role in oracle-db tomcat resin; do
  unit="etc/systemd/system/$role.service"
  tmp=$(mktemp -d)
  ./install.sh "$role" --root "$tmp" >/dev/null
  if FAKE_ACTIVE="$role.service" PATH="$fakebin:$PATH" ./install.sh web --root "$tmp" >/dev/null 2>&1; then
    fail "$role: role switch removed an active shipped unit"
  fi
  [ -f "$tmp/$unit" ] || fail "$role: refused role switch still removed $unit"
  if FAKE_ACTIVE="$role.service" PATH="$fakebin:$PATH" ./uninstall.sh --root "$tmp" >/dev/null 2>&1; then
    fail "$role: uninstall removed an active shipped unit"
  fi
  [ -f "$tmp/$unit" ] || fail "$role: refused uninstall still removed $unit"
  # same role again while active is fine (unit is kept)
  FAKE_ACTIVE="$role.service" PATH="$fakebin:$PATH" ./install.sh "$role" --root "$tmp" >/dev/null \
    || fail "$role: reinstall refused while active"
  # inactive: role switch goes ahead and cleans up
  FAKE_ACTIVE="" PATH="$fakebin:$PATH" ./install.sh web --root "$tmp" >/dev/null || fail "$role: role switch refused while inactive"
  [ ! -e "$tmp/$unit" ] || fail "$role: role switch left $unit"
  # inactive: uninstall goes ahead too
  ./install.sh "$role" --root "$tmp" >/dev/null
  FAKE_ACTIVE="" PATH="$fakebin:$PATH" ./uninstall.sh --root "$tmp" >/dev/null || fail "$role: uninstall refused while inactive"
  [ ! -e "$tmp/$unit" ] || fail "$role: uninstall left $unit"
  rm -rf "$tmp"
done
rm -rf "$fakebin"
echo "ok  active shipped units are never removed"

# --- stop paths cap their own wait below the unit's TimeoutStopSec
to_secs() {  # 90 | 45s | 20min
  case "$1" in *min) echo $(( ${1%min} * 60 )) ;; *s) echo "${1%s}" ;; *) echo "$1" ;; esac
}
num() {  # num <VAR> <file>: value of VAR=<digits> at the start of a line
  local v; v=$(sed -n "s/^$1=\([0-9][0-9]*\)$/\1/p" "$2")
  [ -n "$v" ] || fail "$2: no numeric $1="
  echo "$v"
}
ora=services/oracle-db/files/usr/local/sbin/safe-restart-oracle.sh
ora_stop=$(to_secs "$(sed -n 's/^TimeoutStopSec=//p' services/oracle-db/10-safe-restart.conf)")
ora_worst=$(( $(num LSNR_STATUS_MAX $ora) + $(num LSNR_STOP_MAX $ora) + $(num SHUTDOWN_TIMEOUT_MAX $ora) \
            + 5 + $(num ABORT_MAX $ora) + $(num ABORT_SETTLE_MAX $ora) ))
[ "$ora_worst" -lt "$ora_stop" ] || fail "oracle stop worst case ${ora_worst}s >= TimeoutStopSec ${ora_stop}s"
jq=services/jenkins/files/usr/local/sbin/safe-restart-jenkins-quietdown.sh
j_stop=$(to_secs "$(sed -n 's/^TimeoutStopSec=//p' services/jenkins/10-safe-restart.conf)")
# + ~40s curl/sleep overrun + 120s for Jenkins' own shutdown after the script
j_worst=$(( $(num MAX_WAIT_CAP $jq) + 40 + 120 ))
[ "$j_worst" -le "$j_stop" ] || fail "jenkins stop worst case ${j_worst}s > TimeoutStopSec ${j_stop}s"
grep -qx 'ExecStop=-/usr/local/sbin/safe-restart-oracle.sh stop' services/oracle-db/files/etc/systemd/system/oracle-db.service \
  || fail "oracle-db.service ExecStop must have a leading '-'"
grep -qx 'KillMode=process' services/oracle-db/files/etc/systemd/system/oracle-db.service \
  || fail "oracle-db.service must set KillMode=process"
rs=services/resin/files/usr/local/sbin/safe-restart-resin.sh
r_stop=$(to_secs "$(sed -n 's/^TimeoutStopSec=//p' services/resin/10-safe-restart.conf)")
r_worst=$(( $(num STOP_CMD_MAX $rs) + $(num STOP_WAIT_MAX $rs) + 5 ))
[ "$r_worst" -lt "$r_stop" ] || fail "resin stop worst case ${r_worst}s >= TimeoutStopSec ${r_stop}s"
grep -qx 'ExecStop=-/usr/local/sbin/safe-restart-resin.sh stop' services/resin/files/etc/systemd/system/resin.service \
  || fail "resin.service ExecStop must have a leading '-'"
echo "ok  stop paths fit their TimeoutStopSec (oracle ${ora_worst}/${ora_stop}s, jenkins ${j_worst}/${j_stop}s, resin ${r_worst}/${r_stop}s)"

# --- resin stop exits 0 even when httpd.sh fails or resin.env is empty
tmp=$(mktemp -d)
mkdir -p "$tmp/bin"; printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/httpd.sh"; chmod +x "$tmp/bin/httpd.sh"
out=$(RESIN_HOME="$tmp" "$rs" stop) || fail "resin stop exited non-zero when httpd.sh stop failed"
grep -q 'WARNING httpd.sh stop exited' <<< "$out" || fail "resin stop did not log the failed httpd.sh stop: $out"
env -u RESIN_HOME "$rs" stop >/dev/null || fail "resin stop exited non-zero without RESIN_HOME"
rm -rf "$tmp"
echo "ok  resin stop always exits 0"

# --- oracle script exits 0 for start and stop even when everything fails
tmp=$(mktemp -d)
mkdir -p "$tmp/home/bin"
printf '#!/bin/sh\nexit 1\n' > "$tmp/home/bin/sqlplus"; cp "$tmp/home/bin/sqlplus" "$tmp/home/bin/lsnrctl"
chmod +x "$tmp/home/bin/"*
echo "SAFERESTARTTEST:$tmp/home:Y" > "$tmp/oratab"
out=$(ORATAB="$tmp/oratab" "$ora" start) || fail "oracle start exited non-zero when startup failed"
grep -q 'SAFERESTARTTEST: ERROR startup failed' <<< "$out" || fail "oracle start did not log the failed startup: $out"
out=$(ORATAB="$tmp/oratab" SHUTDOWN_TIMEOUT=99999 "$ora" stop) || fail "oracle stop exited non-zero"
grep -q 'capped to 900' <<< "$out" || fail "oracle stop did not cap SHUTDOWN_TIMEOUT: $out"
out=$(ORATAB="$tmp/oratab" SHUTDOWN_TIMEOUT=abc "$ora" stop) || fail "oracle stop exited non-zero on bad SHUTDOWN_TIMEOUT"
grep -q 'not a number' <<< "$out" || fail "oracle stop accepted non-numeric SHUTDOWN_TIMEOUT: $out"
ORATAB="$tmp/missing" "$ora" stop >/dev/null || fail "oracle stop exited non-zero without an oratab"
rm -rf "$tmp"
echo "ok  oracle start/stop always exit 0"

# --- get.sh installs from a tarball: GitHub layout (top folder + commit in header) and a plain tar
tmp=$(mktemp -d)
git archive --format=tar.gz --prefix=safe-restart-main/ -o "$tmp/gh.tgz" HEAD
want="$(git show HEAD:VERSION)-$(git rev-parse --short=7 HEAD)"
./get.sh web --tarball "$tmp/gh.tgz" --root "$tmp/r1" >/dev/null
grep -qx "version=$want" "$tmp/r1/var/lib/safe-restart/installed" || fail "get.sh: version not $want"
[ -f "$tmp/r1/etc/systemd/system/httpd.service.d/10-safe-restart.conf" ] || fail "get.sh: web role not installed"
./get.sh --uninstall --tarball "$tmp/gh.tgz" --root "$tmp/r1" >/dev/null
[ "$(find "$tmp/r1" -type f | wc -l)" -eq 0 ] || fail "get.sh --uninstall left files"
tar --exclude=.git --exclude=build -czf "$tmp/plain.tgz" .
./get.sh oracle-db --tarball "$tmp/plain.tgz" --root "$tmp/r2" >/dev/null
[ -x "$tmp/r2/usr/local/sbin/safe-restart-oracle.sh" ] || fail "get.sh: plain tarball did not install oracle-db with exec bits"
if ./get.sh web --tarball "$tmp/r2/var/lib/safe-restart/manifest" --root "$tmp/r3" >/dev/null 2>&1; then fail "get.sh accepted a non-tarball"; fi
if ./get.sh >/dev/null 2>&1; then fail "get.sh ran without a role"; fi
rm -rf "$tmp"
echo "ok  get.sh installs/uninstalls from a tarball"

# --- every service sets a finite TimeoutStopSec, so no vendor default (e.g. MySQL's TimeoutSec=0)
#     can let a stop wait forever and hold up a reboot
for conf in services/*/10-safe-restart.conf; do
  v=$(sed -n 's/^TimeoutStopSec=//p' "$conf" | tail -1)
  [ -n "$v" ] || fail "$conf: no TimeoutStopSec"
  [[ "$v" =~ ^[1-9][0-9]*(s|min)?$ ]] || fail "$conf: TimeoutStopSec=$v is not a finite time"
done
echo "ok  every service has a finite TimeoutStopSec"

# --- resin: the pid file the start script writes is the unit's PIDFile=
rs=services/resin/files/usr/local/sbin/safe-restart-resin.sh
mp=$(sed -n 's/^MAINPID_FILE=//p' "$rs")
grep -qx "PIDFile=$mp" services/resin/files/etc/systemd/system/resin.service || fail "resin.service PIDFile= is not $mp"
grep -qx "RuntimeDirectory=$(basename "$(dirname "$mp")")" services/resin/files/etc/systemd/system/resin.service \
  || fail "resin.service RuntimeDirectory= does not hold $mp"
echo "ok  resin PIDFile matches the start script"
