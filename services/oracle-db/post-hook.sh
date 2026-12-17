#!/bin/bash
# systemd only runs ExecStop at reboot if the unit is ACTIVE. On a host where the DBs were
# started some other way, mark the unit active now — the start script skips running DBs,
# so this does not touch them. If any :Y database is down, leave it alone (maybe on purpose).
set -euo pipefail
[ "$(systemctl is-active oracle-db.service || true)" = active ] && { echo "oracle post-hook: unit already active"; exit 0; }
down=""
while IFS=: read -r sid _ flag _; do
  case "$sid" in ''|\#*|\**) continue ;; esac
  [ "${flag:0:1}" = Y ] || continue
  pgrep -f "^ora_pmon_${sid}\$" >/dev/null || down="$down $sid"
done < /etc/oratab
if [ -z "$down" ]; then
  systemctl start oracle-db.service
  echo "oracle post-hook: databases already running; oracle-db.service marked active (no DB was restarted)"
else
  echo "oracle post-hook: WARNING down:$down — unit left inactive, so the NEXT REBOOT WILL NOT SHUT DOWN CLEANLY."
  echo "                  Start them with: sudo systemctl start oracle-db"
fi
