#!/bin/bash
# Preflight for MySQL (role mysql). Check only.
set -euo pipefail
die()  { echo "mysql hook: ERROR $*" >&2; exit 1; }
warn() { echo "mysql hook: WARNING $*"; }

# MariaDB (AL2023's own package) registers mysqld.service as an alias of mariadb.service.
# Drop-ins on an alias name are unreliable, and this role's settings are for MySQL.
id=$(systemctl show -p Id --value mysqld.service 2>/dev/null || true)
[ "$id" = mysqld.service ] || die "mysqld.service is an alias for ${id:-?} on this host (MariaDB?).
  Role mysql is for MySQL Server's own mysqld.service; don't use it here."

# innodb_fast_shutdown=2 makes every stop a crash-style stop (recovery on next start)
if command -v my_print_defaults >/dev/null &&
   grep -Eq -- '^--innodb[-_]fast[-_]shutdown=2$' <<< "$(my_print_defaults mysqld 2>/dev/null || true)"; then
  warn "innodb_fast_shutdown=2 in my.cnf: every reboot will need crash recovery on start"
fi
