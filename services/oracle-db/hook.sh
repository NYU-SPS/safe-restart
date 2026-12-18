#!/bin/bash
# Pre-install checks for oracle-db. Fails the install rather than risk two things managing the DB.
set -euo pipefail
die() { echo "oracle hook: ERROR $*" >&2; exit 1; }
warn() { echo "oracle hook: WARNING $*"; }

id oracle >/dev/null 2>&1 || die "no 'oracle' user on this host"
getent group oinstall >/dev/null || die "no 'oinstall' group (edit User=/Group= via a drop-in if yours differ)"
[ -r /etc/oratab ] || die "/etc/oratab not found"
grep -Eq '^[^#*][^:]*:[^:]+:Y' /etc/oratab || warn "no :Y entries in /etc/oratab; the unit will start/stop nothing"

# Oracle Restart / Grid Infrastructure already manages startup and shutdown
if [ -e /etc/oracle/olr.loc ] || pgrep -x ohasd.bin >/dev/null; then
  die "Oracle Restart/Grid Infrastructure detected (ohasd). It already handles DB start/stop; don't use this role here."
fi
# Other start mechanisms that would fight with this unit. (A hand-written oracle-db.service
# is refused by install.sh itself, before hooks run.)
for f in /etc/init.d/dbora /etc/rc.d/init.d/dbora; do
  if [ -e "$f" ]; then die "$f exists; remove/disable it before switching to oracle-db.service"; fi
done
for u in $(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}' | grep -iE 'oracle|dbora' | grep -vx 'oracle-db.service' || true); do
  if [ "$(systemctl is-enabled "$u" 2>/dev/null)" = enabled ]; then
    die "$u is enabled and may also start/stop Oracle; disable it first"
  fi
done
if grep -q '@reboot' <<< "$(crontab -l -u oracle 2>/dev/null || true)"; then
  warn "oracle's crontab has an @reboot entry; make sure it doesn't also start the DB"
fi

if [ ! -f /etc/safe-restart/oracle.env ]; then
  install -d -m 755 /etc/safe-restart
  cat > /etc/safe-restart/oracle.env <<'EOT'
# Optional overrides for safe-restart-oracle.sh
#ORATAB=/etc/oratab
#SHUTDOWN_TIMEOUT=600
#LISTENER_NAME=LISTENER
#LISTENER_HOME=/u01/app/oracle/product/19.0.0/dbhome_1
EOT
  chmod 644 /etc/safe-restart/oracle.env
fi
