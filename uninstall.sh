#!/bin/bash
# Removes every file safe-restart installed on this host (per the manifest) and reloads systemd.
# Leaves /etc/safe-restart/ (credentials) alone; delete it by hand if wanted.
#   sudo ./uninstall.sh            or   ./uninstall.sh --root DIR
set -euo pipefail
ROOT=""; [ "${1:-}" = "--root" ] && ROOT="${2:?}"
MANIFEST="$ROOT/var/lib/safe-restart/manifest"
[ -z "$ROOT" ] && [ "$(id -u)" -ne 0 ] && { echo "run as root" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "nothing installed"; exit 0; }
while IFS= read -r f; do [ -n "$f" ] && rm -fv "$ROOT$f"; done < "$MANIFEST"
rm -rf "$ROOT/var/lib/safe-restart"
[ -z "$ROOT" ] && systemctl daemon-reload
echo "safe-restart removed."
