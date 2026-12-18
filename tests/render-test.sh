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
