#!/bin/bash
# safe-restart installer — runs ON the server.
#
#   sudo ./install.sh <role>             install/refresh the role on this host
#   ./install.sh <role> --root DIR       render files into DIR only (tests; no hooks, changes nothing outside DIR)
#   sudo ./install.sh <role> --no-enable install but don't `systemctl enable` the services
#
# For each service in roles/<role>.role (START order) it installs:
#   /etc/systemd/system/<svc>.service.d/10-safe-restart.conf  from services/<svc>/ (or services/_default/)
#   /etc/systemd/system/<svc>.service.d/20-safe-restart-order.conf  generated After= ordering
#   anything under services/<svc>/files/  (mirrors the root filesystem)
# services/<svc>/hook.sh runs first as a preflight (before any file changes); post-hook.sh runs
# after the units are reloaded and enabled. A shipped unit is never installed over a packaged,
# hand-written or masked one, and never removed while it is active.
# Settings folder lookup: services/<unit>/, else services/_default/.
# Files from a previous install are removed first (tracked in /var/lib/safe-restart/manifest),
# so changing a host's role cleans up.
# Never restarts services — changes take effect on the next restart/reboot.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
die() { echo "install.sh: $*" >&2; exit 1; }

# Settings folder for a unit: services/<unit>/, else services/_default/.
svc_dir() {
  if [ -d "$HERE/services/$1" ]; then echo "$HERE/services/$1"; else echo "$HERE/services/_default"; fi
}
# True if this repo ships the unit file itself (e.g. oracle-db, which has no vendor unit)
ships_unit() { [ -f "$(svc_dir "$1")/files/etc/systemd/system/$1.service" ]; }

ROLE=""; ROOT=""; ENABLE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="${2:?--root needs a directory}"; shift 2 ;;
    --no-enable) ENABLE=0; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) [ -z "$ROLE" ] || die "only one role allowed"; ROLE="$1"; shift ;;
  esac
done
[ -n "$ROLE" ] || die "usage: install.sh <role> [--root DIR] [--no-enable]"
ROLE_FILE="$HERE/roles/$ROLE.role"
[ -f "$ROLE_FILE" ] || die "no such role: $ROLE (see roles/)"
# shellcheck source=/dev/null
. "$ROLE_FILE"
[ -n "${SERVICES:-}" ] || die "$ROLE_FILE does not set SERVICES"

LIVE=0; [ -z "$ROOT" ] && LIVE=1
[ "$LIVE" -eq 0 ] || [ "$(id -u)" -eq 0 ] || die "run as root (or use --root DIR)"

STATE_DIR="$ROOT/var/lib/safe-restart"
MANIFEST="$STATE_DIR/manifest"
VERSION=$(cat "$HERE/VERSION" 2>/dev/null || echo unknown)

# --- preflight. Runs BEFORE any file is changed, so a failing check leaves the host exactly
# as it was. The unit checks below also run with --root (against DIR) so tests can exercise them.

# A unit we ship must never replace a package's unit, a hand-written one, or a mask.
for svc in $SERVICES; do
  ships_unit "$svc" || continue
  unit="/etc/systemd/system/$svc.service"
  [ ! -e "$ROOT/usr/lib/systemd/system/$svc.service" ] \
    || die "$svc.service comes with a package on this host (/usr/lib/systemd/system); safe-restart
  only adds drop-ins to packaged units and won't ship its own over it. Don't use role $ROLE here."
  if [ -e "$ROOT$unit" ] || [ -L "$ROOT$unit" ]; then
    grep -qs 'safe-restart' "$ROOT$unit" || die "$unit already exists and wasn't installed by safe-restart
  (hand-written, or masked). Back it up and remove it (sudo mv $unit /root/$svc.service.bak), then deploy again."
  fi
done

# Units we shipped earlier that this role no longer includes. Removing one while it is active
# would leave the running service with no ExecStop at reboot (systemd would just kill it),
# so refuse; install never stops services itself. Checks this machine's systemd.
DROPPED=()
if [ -f "$MANIFEST" ]; then
  while IFS= read -r f; do
    [[ "$f" =~ ^/etc/systemd/system/([^/]+\.service)$ ]] || continue
    u=${BASH_REMATCH[1]}
    case " $SERVICES " in *" ${u%.service} "*) continue ;; esac
    DROPPED+=("$u")
  done < "$MANIFEST"
fi
for u in ${DROPPED[@]+"${DROPPED[@]}"}; do
  if systemctl is-active --quiet "$u" 2>/dev/null; then
    die "$u is running and role $ROLE no longer includes it. Removing its unit now would leave
  nothing to stop it cleanly at reboot. In a quiet moment run: sudo systemctl stop $u
  then deploy again."
  fi
done

# Live only: units exist, then pre-hooks. Role variables are exported to hooks.
if [ "$LIVE" -eq 1 ]; then
  for svc in $SERVICES; do
    ships_unit "$svc" && continue
    [ -n "$(systemctl list-unit-files "$svc.service" --no-legend 2>/dev/null)" ] \
      || die "role $ROLE expects $svc.service but it is not installed on this host"
  done
  set -a
  # shellcheck source=/dev/null
  . "$ROLE_FILE"
  set +a
  for svc in $SERVICES; do
    hook="$(svc_dir "$svc")/hook.sh"
    if [ -x "$hook" ]; then echo "--- hook: $svc"; "$hook"; fi
  done
fi

# --- remove files from previous install
# Disable dropped units first: disable needs the unit file, and a leftover enable link
# would point at a removed unit.
if [ "$LIVE" -eq 1 ]; then
  for u in ${DROPPED[@]+"${DROPPED[@]}"}; do
    systemctl disable "$u" || echo "WARNING: could not disable $u"
  done
fi
if [ -f "$MANIFEST" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] && rm -f "$ROOT$f"
  done < "$MANIFEST"
fi
mkdir -p "$STATE_DIR"
: > "$MANIFEST.new"

put() {  # put <src> <dest-abs-path> <mode>
  install -D -m "$3" "$1" "$ROOT$2"
  echo "$2" >> "$MANIFEST.new"
}

prev=""
for svc in $SERVICES; do
  src=$(svc_dir "$svc")
  dropdir="/etc/systemd/system/$svc.service.d"

  put "$src/10-safe-restart.conf" "$dropdir/10-safe-restart.conf" 644

  tmp=$(mktemp)
  {
    echo "# Generated by safe-restart $VERSION for role '$ROLE'. Do not edit on hosts."
    echo "# Start order: $SERVICES   (stop order is the reverse)"
    echo "[Unit]"
    [ -n "$prev" ] && echo "After=$prev"
  } > "$tmp"
  put "$tmp" "$dropdir/20-safe-restart-order.conf" 644
  rm -f "$tmp"

  if [ -d "$src/files" ]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$src/files"}"
      mode=644; [ -x "$f" ] && mode=755
      put "$f" "$rel" "$mode"
    done < <(find "$src/files" -type f -print0)
  fi

  prev="${prev:+$prev }$svc.service"
done
mv "$MANIFEST.new" "$MANIFEST"
printf 'role=%s\nversion=%s\ninstalled=%s\n' "$ROLE" "$VERSION" "$(date -Is)" > "$STATE_DIR/installed"

if [ "$LIVE" -eq 0 ]; then
  echo "Rendered role '$ROLE' into $ROOT (no hooks or systemctl run)."
  exit 0
fi

UNITS=()
for svc in $SERVICES; do UNITS+=("$svc.service"); done
systemctl daemon-reload
systemd-analyze verify "${UNITS[@]}" || echo "WARNING: systemd-analyze reported issues (see above)"
if [ "$ENABLE" -eq 1 ]; then systemctl enable "${UNITS[@]}"; fi

# post-hooks run after units are loaded/enabled
for svc in $SERVICES; do
  hook="$(svc_dir "$svc")/post-hook.sh"
  if [ -x "$hook" ]; then echo "--- post-hook: $svc"; "$hook"; fi
done

echo
echo "safe-restart $VERSION installed, role '$ROLE':"
for svc in $SERVICES; do
  printf '  %-12s enabled=%-8s Restart=%-11s TimeoutStop=%s\n' "$svc" \
    "$(systemctl is-enabled "$svc" 2>/dev/null || true)" \
    "$(systemctl show "$svc" -p Restart --value)" \
    "$(systemctl show "$svc" -p TimeoutStopUSec --value)"
done
echo "Nothing was restarted; settings apply on next restart/reboot."
