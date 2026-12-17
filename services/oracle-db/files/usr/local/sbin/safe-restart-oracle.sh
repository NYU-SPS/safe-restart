#!/bin/bash
# safe-restart-oracle.sh start|stop|status — run as the oracle user by oracle-db.service.
#
# stop:  1. stop the listener (no new connections)
#        2. SHUTDOWN IMMEDIATE every running :Y database in /etc/oratab, in parallel
#           (rolls back open transactions, disconnects sessions, clean checkpoint)
#        3. if one hasn't finished after SHUTDOWN_TIMEOUT seconds, SHUTDOWN ABORT it
#           (data is safe; the next startup does instance recovery automatically)
# start: start the listener, then STARTUP every :Y database that isn't already running.
#        Already-running databases are left alone, so `start` is safe to repeat.
#
# Settings (optional) in /etc/safe-restart/oracle.env:
#   ORATAB=/etc/oratab  SHUTDOWN_TIMEOUT=600  LISTENER_NAME=LISTENER  LISTENER_HOME=<home>
set -u
ORATAB="${ORATAB:-/etc/oratab}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-600}"
LISTENER_NAME="${LISTENER_NAME:-LISTENER}"
log() { echo "oracle: $*"; }

SIDS=(); HOMES=()
while IFS=: read -r sid home flag _; do
  case "$sid" in ''|\#*|\**) continue ;; esac
  [ "${flag:0:1}" = "Y" ] || continue
  SIDS+=("$sid"); HOMES+=("$home")
done < "$ORATAB"
[ "${#SIDS[@]}" -gt 0 ] || { log "no databases flagged :Y in $ORATAB; nothing to do"; exit 0; }
LISTENER_HOME="${LISTENER_HOME:-${HOMES[0]}}"

ora_env() {  # ora_env <home> <sid> <command...>
  local home=$1 sid=$2; shift 2
  ORACLE_HOME="$home" ORACLE_SID="$sid" PATH="$home/bin:$PATH" LD_LIBRARY_PATH="$home/lib" "$@"
}
sql() {  # sql <home> <sid> <statement>
  printf 'whenever sqlerror exit failure\n%s\nexit\n' "$3" | ora_env "$1" "$2" sqlplus -S -L "/ as sysdba"
}
running() { pgrep -f "^ora_pmon_$1\$" >/dev/null; }

stop_db() {
  local sid=$1 home=$2
  if ! running "$sid"; then log "$sid: not running"; return 0; fi
  log "$sid: shutdown immediate (max ${SHUTDOWN_TIMEOUT}s)"
  if timeout "$SHUTDOWN_TIMEOUT" bash -c "$(declare -f ora_env sql); sql '$home' '$sid' 'shutdown immediate'" \
     && ! running "$sid"; then
    log "$sid: stopped cleanly"; return 0
  fi
  log "$sid: WARNING immediate did not finish; shutdown abort (instance recovery on next start)"
  sql "$home" "$sid" "shutdown abort" || true
  sleep 2
  if running "$sid"; then log "$sid: ERROR still running after abort"; return 1; fi
  log "$sid: stopped (aborted)"
}

start_db() {
  local sid=$1 home=$2
  if running "$sid"; then log "$sid: already running"; return 0; fi
  log "$sid: startup"
  sql "$home" "$sid" "startup" || true
  # sqlplus can exit 0 on a failed STARTUP, so check the instance itself
  if running "$sid"; then log "$sid: started"; else log "$sid: ERROR startup failed"; return 1; fi
}

listener() {  # listener start|stop
  if ora_env "$LISTENER_HOME" "${SIDS[0]}" lsnrctl status "$LISTENER_NAME" >/dev/null 2>&1; then
    [ "$1" = stop ] || { log "listener $LISTENER_NAME: already running"; return 0; }
  else
    [ "$1" = start ] || { log "listener $LISTENER_NAME: not running"; return 0; }
  fi
  log "listener $LISTENER_NAME: $1"
  ora_env "$LISTENER_HOME" "${SIDS[0]}" lsnrctl "$1" "$LISTENER_NAME" >/dev/null || log "listener: WARNING $1 failed"
}

rc=0
case "${1:-}" in
  stop)
    listener stop
    pids=()
    for i in "${!SIDS[@]}"; do stop_db "${SIDS[$i]}" "${HOMES[$i]}" & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    ;;
  start)
    listener start
    for i in "${!SIDS[@]}"; do start_db "${SIDS[$i]}" "${HOMES[$i]}" || rc=1; done
    ;;
  status)
    for sid in "${SIDS[@]}"; do
      if running "$sid"; then log "$sid: running"; else log "$sid: down"; fi
    done
    ;;
  *) echo "usage: $0 start|stop|status" >&2; exit 2 ;;
esac
exit "$rc"
