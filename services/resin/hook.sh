#!/bin/bash
# Preflight for Resin 2.1 (httpd.sh / wrapper.pl). Runs before any file changes; fails with
# fix-it steps instead of guessing. Writes only /etc/safe-restart/resin.env.
#
# systemd starts services with an empty environment, while Resin today is started from a
# login shell or a start script that exports JAVA_HOME, AWS_SECRET_JDBC_REGION, etc. So on
# first install the environment is copied from the RUNNING Resin JVM (/proc/<pid>/environ).
set -euo pipefail
die()  { echo "resin hook: ERROR $*" >&2; exit 1; }
warn() { echo "resin hook: WARNING $*"; }
ENV_FILE=/etc/safe-restart/resin.env
MATCH='com\.caucho\.server\.http\.HttpServer'
# Copied from the running JVM's environment if set. Credentials (AWS_ACCESS_KEY_ID, ...) never are.
KEEP="JAVA_HOME RESIN_HOME CLASSPATH LD_LIBRARY_PATH LANG LC_ALL TZ
      AWS_SECRET_JDBC_REGION AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE"
# Shell noise not worth mentioning when listing what wasn't copied
IGNORE='^(PATH|HOME|SHELL|USER|USERNAME|LOGNAME|MAIL|TERM|PWD|OLDPWD|SHLVL|HOSTNAME|HIST[A-Z]*|_|LS_COLORS|LESSOPEN|DISPLAY|which_declare|BASH_FUNC_.*|SSH_.*|SUDO_.*|XDG_.*|MOTD_SHOWN|COLORTERM|EDITOR|PAGER|SELINUX_.*|DBUS_.*|S_COLORS|INVOCATION_ID|JOURNAL_STREAM)$'

# --- 1. Find the running Resin. wrapper.pl, the JVM and the process between them
#        (wrapper.pl -> sh? -> java) can all carry the class name, so tell them apart by what they run.
wrappers=(); jvms=()
for p in $(pgrep -f "$MATCH" || true); do
  c=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null) || continue
  exe=$(readlink "/proc/$p/exe" 2>/dev/null || true)
  if [[ "$c" == *wrapper.pl* ]] && [[ "$exe" == */perl* ]]; then wrappers+=("$p")
  elif [ "$(basename "$exe")" = java ]; then jvms+=("$p")
  fi
done
[ "${#wrappers[@]}" -le 1 ] || die "found ${#wrappers[@]} wrapper.pl processes (pids ${wrappers[*]}); this role manages one Resin per host"
[ "${#jvms[@]}" -le 1 ] || die "found ${#jvms[@]} Resin JVMs (pids ${jvms[*]}); this role manages one Resin per host"

# --- 2. Write resin.env on first install; keep an existing one
if [ ! -f "$ENV_FILE" ]; then
  [ "${#jvms[@]}" -eq 1 ] || die "Resin isn't running, so the environment it needs (JAVA_HOME, and
  e.g. AWS_SECRET_JDBC_REGION from your start script) can't be copied from it. Either start Resin
  the usual way and run this again, or create $ENV_FILE by hand:
    RESIN_HOME=/usr/local/resin
    RESIN_USER=root
    JAVA_HOME=/usr/lib/jvm/<your-java>
    AWS_SECRET_JDBC_REGION=us-east-1
  (plus anything else your start script exports before httpd.sh)."
  jvm=${jvms[0]}
  wrapper=${wrappers[0]:-}
  [ -n "$wrapper" ] || die "the Resin JVM (pid $jvm) is running without wrapper.pl, so it wasn't started with
  httpd.sh start; resin.service only knows how to run Resin through httpd.sh"
  envdump=$(tr '\0' '\n' < "/proc/$jvm/environ")
  getv() { sed -n "s/^$1=//p" <<< "$envdump" | head -1; }
  cmd=$(tr '\0' '\n' < "/proc/$jvm/cmdline")

  home=$(getv RESIN_HOME)
  [ -n "$home" ] || home=$(sed -n 's/^-Dresin\.home=//p' <<< "$cmd" | head -1)
  if [ -z "$home" ] && [ -n "$wrapper" ]; then
    wp=$(grep -m1 'wrapper\.pl$' <<< "$(tr '\0' '\n' < "/proc/$wrapper/cmdline")" || true)
    case "$wp" in /*) home=$(dirname "$(dirname "$wp")") ;; esac
  fi
  [ -n "$home" ] || { [ -x /usr/local/resin/bin/httpd.sh ] && home=/usr/local/resin; } \
    || die "can't tell where Resin lives. Create $ENV_FILE with RESIN_HOME=/path/to/resin (see above)"

  user=$(ps -o user= -p "${wrapper:-$jvm}" | tr -d ' ')
  java_home=$(getv JAVA_HOME)
  if [ -z "$java_home" ]; then
    exe=$(readlink -f "/proc/$jvm/exe")   # .../bin/java -> JAVA_HOME = two levels up
    java_home=$(dirname "$(dirname "$exe")")
  fi

  # Resin's pid file: the one in RESIN_HOME that holds wrapper.pl's pid (httpd.pid unless -pid was used)
  # resin.service needs it: the start waits for it and hands its pid to systemd.
  pidfile=""
  while IFS= read -r f; do
    [ "$(tr -dc 0-9 < "$f")" = "$wrapper" ] && { pidfile=$f; break; }
  done < <(find "$home" -maxdepth 2 -name '*.pid' -type f 2>/dev/null)
  [ -n "$pidfile" ] || die "no pid file in $home holds wrapper.pl's pid $wrapper. If Resin is started with
  -pid <file>, create $ENV_FILE by hand (see above) with RESIN_PID=<that file>"

  safe='^[A-Za-z0-9_./:@,+=-]*$'
  out="# Used by resin.service (safe-restart). Edit here, not in the unit.
# Copied on $(date -Is) from the running Resin (JVM pid $jvm, started outside systemd).
RESIN_HOME=$home
RESIN_USER=${user:-root}
JAVA_HOME=$java_home"
  [ -z "$pidfile" ] || [ "$pidfile" = "$home/httpd.pid" ] || out+="
RESIN_PID=$pidfile"
  out+="
# Environment the running JVM had:"
  for k in $KEEP; do
    case $k in JAVA_HOME|RESIN_HOME) continue ;; esac
    v=$(getv "$k")
    [ -n "$v" ] || continue
    [[ "$v" =~ $safe ]] || die "$k in Resin's environment has characters this can't copy safely ($k=$v);
  create $ENV_FILE by hand"
    out+="
$k=$v"
  done
  for k in RESIN_HOME JAVA_HOME; do
    v=$(grep -m1 "^$k=" <<< "$out" | cut -d= -f2-)
    [[ "$v" =~ $safe ]] || die "$k=$v has characters this can't copy safely; create $ENV_FILE by hand"
  done

  for k in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
    [ -z "$(getv "$k")" ] || warn "Resin's environment has $k; credentials are NOT copied. Use the instance role
  (or AWS_PROFILE) instead, or Resin under systemd won't have them"
  done
  others=$(cut -d= -f1 <<< "$envdump" | grep -Ev "$IGNORE" | grep -vxF -f <(tr -s ' \n' '\n' <<< "$KEEP") | tr '\n' ' ' || true)
  [ -z "$others" ] || warn "the running JVM also has these variables, NOT copied: $others
  If Resin or the app needs any of them, add them to $ENV_FILE"

  install -d -m 755 /etc/safe-restart
  printf '%s\n' "$out" > "$ENV_FILE"
  chmod 644 "$ENV_FILE"
  echo "resin hook: wrote $ENV_FILE — check it:"
  sed 's/^/    /' "$ENV_FILE"
fi

# --- 3. Check what's in resin.env
# shellcheck source=/dev/null
. "$ENV_FILE"
: "${RESIN_HOME:?RESIN_HOME not set in $ENV_FILE}"
RESIN_USER=${RESIN_USER:-root}
[ -x "$RESIN_HOME/bin/httpd.sh" ] || die "no executable $RESIN_HOME/bin/httpd.sh (fix RESIN_HOME in $ENV_FILE)"
[ -f "$RESIN_HOME/bin/wrapper.pl" ] || die "no $RESIN_HOME/bin/wrapper.pl (fix RESIN_HOME in $ENV_FILE)"
grep -q 'wrapper\.pl' "$RESIN_HOME/bin/httpd.sh" || die "$RESIN_HOME/bin/httpd.sh doesn't call wrapper.pl;
  this service is for Resin 2.x's httpd.sh only"
id "$RESIN_USER" >/dev/null 2>&1 || die "RESIN_USER=$RESIN_USER doesn't exist (fix $ENV_FILE)"
if [ -n "${JAVA_HOME:-}" ] && [ ! -x "$JAVA_HOME/bin/java" ]; then die "JAVA_HOME=$JAVA_HOME has no bin/java (fix $ENV_FILE)"; fi

# End-to-end, the way systemd will run it: as RESIN_USER, with only resin.env and systemd's PATH.
# java -version and perl -c (compile only) don't start anything or touch the running Resin.
envargs=(PATH="${JAVA_HOME:+$JAVA_HOME/bin:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin")
while IFS= read -r line; do envargs+=("$line"); done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$ENV_FILE")
as_user=(); [ "$RESIN_USER" = root ] || as_user=(runuser -u "$RESIN_USER" --)
for check in "java -version" "perl -c $RESIN_HOME/bin/wrapper.pl"; do
  # shellcheck disable=SC2086  # $check is split into command + args on purpose
  if ! out=$(cd / && timeout 60 ${as_user[@]+"${as_user[@]}"} env -i "${envargs[@]}" $check </dev/null 2>&1); then
    die "as $RESIN_USER with only $ENV_FILE, '$check' failed, so resin.service would too:
$(tail -5 <<< "$out" | sed 's/^/    /')"
  fi
done
${as_user[@]+"${as_user[@]}"} test -r "$RESIN_HOME/conf/resin.conf" || die "$RESIN_USER can't read $RESIN_HOME/conf/resin.conf"

# --- 4. Nothing else may start Resin at boot, or there would be two copies (or two managers)
for u in $(systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print $1}'); do
  [ "$u" = resin.service ] && continue
  if grep -q 'httpd\.sh\|wrapper\.pl\|caucho' <<< "$(systemctl cat "$u" 2>/dev/null)"; then
    die "$u is enabled and also starts Resin; disable it first (sudo systemctl disable $u)"
  fi
done
for f in /etc/rc.d/init.d/* /etc/init.d/*; do
  if [ ! -f "$f" ] || ! grep -qs 'wrapper\.pl\|caucho\|resin/bin/httpd\.sh' "$f"; then continue; fi
  n=$(basename "$f")
  if compgen -G "/etc/rc.d/rc[2-5].d/S??$n" >/dev/null || compgen -G "/etc/rc[2-5].d/S??$n" >/dev/null; then
    die "init script $f starts Resin at boot. Turn it off first (sudo chkconfig $n off, or remove
  its S??$n links in /etc/rc.d/rc[2-5].d), and stop using it to start/stop Resin"
  fi
  warn "init script $f (not enabled at boot) also controls Resin; use systemctl start/stop resin instead"
done
if grep -qs 'httpd\.sh\|wrapper\.pl\|resin' /etc/rc.d/rc.local /etc/rc.local; then
  warn "rc.local seems to start Resin; remove that line or it will start twice (resin.service will refuse the second copy)"
fi
for u in root "$RESIN_USER"; do
  if grep -q 'httpd\.sh\|resin' <<< "$(crontab -l -u "$u" 2>/dev/null || true)"; then
    warn "$u's crontab mentions Resin; if that starts it at @reboot, remove it"
  fi
done

# --- 5. Open-files limit: under systemd the soft limit is 1024 unless set
if [ "${#jvms[@]}" -eq 1 ]; then
  nofile=$(awk '/Max open files/ {print $4}' "/proc/${jvms[0]}/limits" 2>/dev/null || true)
  if [[ "$nofile" =~ ^[0-9]+$ ]] && [ "$nofile" -gt 1024 ]; then
    warn "Resin runs today with an open-files limit of $nofile; under systemd it gets 1024. If it needs more,
  ask to add LimitNOFILE=$nofile to services/resin/10-safe-restart.conf"
  fi
fi
