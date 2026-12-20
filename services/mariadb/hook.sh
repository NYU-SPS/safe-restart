#!/bin/bash
# Preflight for MariaDB (role workshop). Check only.
set -euo pipefail
die()  { echo "mariadb hook: ERROR $*" >&2; exit 1; }
warn() { echo "mariadb hook: WARNING $*"; }

# Drop-ins must go on the real unit, not an alias of it.
id=$(systemctl show -p Id --value mariadb.service 2>/dev/null || true)
[ "$id" = mariadb.service ] || die "mariadb.service is an alias for ${id:-?} on this host.
  This service is for the MariaDB server's own mariadb.service (for MySQL use mysqld)."

# innodb_fast_shutdown=2 makes every stop a crash-style stop (recovery on next start)
if command -v my_print_defaults >/dev/null &&
   grep -Eq -- '^--innodb[-_]fast[-_]shutdown=2$' <<< "$(my_print_defaults mysqld server mariadb 2>/dev/null || true)"; then
  warn "innodb_fast_shutdown=2 in my.cnf: every reboot will need crash recovery on start"
fi
