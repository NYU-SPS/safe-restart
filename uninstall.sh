#!/bin/bash
# Removes every file safe-restart installed on this host (per the manifest) and reloads systemd.
# Leaves /etc/safe-restart/ (credentials) alone; delete it by hand if wanted.
# Refuses while a unit safe-restart shipped (oracle-db, tomcat, resin) is active: removing it would
# leave the running service with nothing to stop it cleanly at reboot. Stop it first.
#   sudo ./uninstall.sh            or   ./uninstall.sh --root DIR
set -euo pipefail
ROOT=""; [ "${1:-}" = "--root" ] && ROOT="${2:?}"
MANIFEST="$ROOT/var/lib/safe-restart/manifest"
[ -z "$ROOT" ] && [ "$(id -u)" -ne 0 ] && { echo "run as root" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "nothing installed"; exit 0; }

SHIPPED=()
while IFS= read -r f; do
  [[ "$f" =~ ^/etc/systemd/system/([^/]+\.service)$ ]] && SHIPPED+=("${BASH_REMATCH[1]}")
done < "$MANIFEST"
for u in ${SHIPPED[@]+"${SHIPPED[@]}"}; do
  if systemctl is-active --quiet "$u" 2>/dev/null; then
    echo "uninstall: $u is running under the unit safe-restart shipped. Removing it now would leave" >&2
    echo "  nothing to stop it cleanly at reboot. In a quiet moment run: sudo systemctl stop $u" >&2
    echo "  then uninstall again. Nothing was changed." >&2
    exit 1
  fi
done
# Disable before removing: disable needs the unit file, and a leftover enable link would dangle
if [ -z "$ROOT" ]; then
  for u in ${SHIPPED[@]+"${SHIPPED[@]}"}; do
    systemctl disable "$u" || echo "WARNING: could not disable $u"
  done
fi

while IFS= read -r f; do [ -n "$f" ] && rm -fv "$ROOT$f"; done < "$MANIFEST"
rm -rf "$ROOT/var/lib/safe-restart"
[ -z "$ROOT" ] && systemctl daemon-reload
echo "safe-restart removed."
