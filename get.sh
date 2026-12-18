#!/bin/bash
# Install safe-restart on THIS host straight from GitHub: no SSM Run Command, no S3 bucket.
#
#   curl -fsSL https://raw.githubusercontent.com/NYU-SPS/safe-restart/main/get.sh | sudo bash -s -- <role>
#   sudo ./get.sh <role> [--ref REF] [--no-enable]
#   sudo ./get.sh --uninstall
#   ./get.sh <role> --tarball FILE [--root DIR]     offline: install from a downloaded tarball
#
# Downloads the repo at REF (branch, tag or commit; default main) into a temp dir, runs
# install.sh <role> (or uninstall.sh) from it, and deletes the temp dir. Nothing is restarted.
# The version is recorded as <VERSION>-<commit> in /var/lib/safe-restart/installed, the same
# as SSM deploys, so every host can be traced to a commit.
set -euo pipefail
REPO=NYU-SPS/safe-restart
die() { echo "get.sh: $*" >&2; exit 1; }
usage() {
  cat <<'EOT'
usage: get.sh <role> [--ref REF] [--no-enable] [--repo OWNER/NAME] [--tarball FILE] [--root DIR]
       get.sh --uninstall [--ref REF] [--tarball FILE] [--root DIR]
  --ref REF        branch, tag or commit to install (default: main). Pin a tag/commit for fleets.
  --no-enable      passed to install.sh: don't `systemctl enable` the services
  --tarball FILE   use this .tar.gz of the repo instead of downloading (hosts without github.com access)
  --root DIR       passed to install.sh/uninstall.sh: render into DIR only (testing)
Roles: see roles/*.role in the repo (e.g. jenkins-web, tomcat, resin, oracle-db, web).
EOT
}

ROLE=""; REF=main; TARBALL=""; UNINSTALL=0; PASS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF="${2:?--ref needs a value}"; shift 2 ;;
    --repo) REPO="${2:?--repo needs OWNER/NAME}"; shift 2 ;;
    --tarball) TARBALL="${2:?--tarball needs a file}"; shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    --root) PASS+=(--root "${2:?--root needs a directory}"); shift 2 ;;
    --no-enable) PASS+=(--no-enable); shift ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option $1" ;;
    *) [ -z "$ROLE" ] || die "only one role allowed"; ROLE="$1"; shift ;;
  esac
done
if [ "$UNINSTALL" -eq 1 ]; then
  [ -z "$ROLE" ] || die "--uninstall takes no role"
else
  [ -n "$ROLE" ] || { usage >&2; die "no role given"; }
fi

d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
# Hooks and scripts run from here, so it must allow exec (CIS-hardened hosts mount /tmp noexec)
if grep -qx noexec <<< "$(findmnt -no OPTIONS -T "$d" 2>/dev/null | tr , '\n' || true)"; then
  die "$d is on a noexec mount. Rerun with an exec-able temp dir: sudo TMPDIR=/root bash get.sh ..."
fi

if [ -n "$TARBALL" ]; then
  [ -r "$TARBALL" ] || die "can't read $TARBALL"
  src="$TARBALL"
else
  url="https://codeload.github.com/$REPO/tar.gz/$REF"
  echo "get.sh: downloading $REPO @ $REF"
  curl -fsSL --proto '=https' --retry 3 -o "$d/src.tgz" "$url" \
    || die "download failed: $url
  Can this host reach github.com over HTTPS? Is '$REF' a branch, tag or commit of $REPO?"
  src="$d/src.tgz"
fi

mkdir "$d/x"
tar -xzf "$src" -C "$d/x" || die "$src is not a .tar.gz"
# GitHub tarballs have one top folder (safe-restart-<ref>/); a plain tar of the repo may not
top="$d/x"
if [ ! -f "$top/install.sh" ]; then
  for sub in "$d"/x/*/; do top="${sub%/}"; break; done
fi
[ -f "$top/install.sh" ] && [ -f "$top/VERSION" ] || die "$src doesn't look like safe-restart (no install.sh/VERSION)"

# git archive (which GitHub uses) records the commit in the tarball's first header
sha=$(gzip -dc "$src" 2>/dev/null | head -c 2048 | LC_ALL=C grep -ao 'comment=[0-9a-f]\{40\}' | head -1 | cut -c9-15 || true)
if [ -n "$sha" ]; then echo "$(cat "$top/VERSION")-$sha" > "$top/VERSION"; fi
echo "get.sh: safe-restart $(cat "$top/VERSION")"

# </dev/null: under `curl ... | bash` stdin is this script itself, so nothing below may read it
if [ "$UNINSTALL" -eq 1 ]; then
  bash "$top/uninstall.sh" ${PASS[@]+"${PASS[@]}"} </dev/null
else
  bash "$top/install.sh" "$ROLE" ${PASS[@]+"${PASS[@]}"} </dev/null
fi
