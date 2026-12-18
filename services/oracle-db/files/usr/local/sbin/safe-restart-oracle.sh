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
# Both always exit 0. A failed start must not mark the unit failed: systemd would then
# skip ExecStop at reboot for the databases that DID start. Problems are logged as ERROR.
# Nothing here ever kills a process: a step that overruns its limit is left running and
# the script moves on (a hung SHUTDOWN IMMEDIATE is superseded by SHUTDOWN ABORT).
#
# Settings (optional) in /etc/safe-restart/oracle.env:
#   ORATAB=/etc/oratab  SHUTDOWN_TIMEOUT=600  LISTENER_NAME=LISTENER  LISTENER_HOME=<home>
set -u

# Time limits for stop. Worst case is the sum of all five, which must stay below
# TimeoutStopSec in oracle-db.service.d/10-safe-restart.conf (20min = 1200s);
# tests/render-test.sh checks this.
LSNR_STATUS_MAX=30
LSNR_STOP_MAX=60
SHUTDOWN_TIMEOUT_MAX=900
ABORT_MAX=120
ABORT_SETTLE_MAX=30

ORATAB="${ORATAB:-/etc/oratab}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-600}"
LISTENER_NAME="${LISTENER_NAME:-LISTENER}"
log() { echo "oracle: $*"; }

case "$SHUTDOWN_TIMEOUT" in ''|*[!0-9]*) log "WARNING SHUTDOWN_TIMEOUT='$SHUTDOWN_TIMEOUT' is not a number; using 600"; SHUTDOWN_TIMEOUT=600 ;; esac
if [ "$SHUTDOWN_TIMEOUT" -gt "$SHUTDOWN_TIMEOUT_MAX" ]; then
  log "WARNING SHUTDOWN_TIMEOUT=$SHUTDOWN_TIMEOUT capped to $SHUTDOWN_TIMEOUT_MAX (unit stop limit)"
  SHUTDOWN_TIMEOUT=$SHUTDOWN_TIMEOUT_MAX
fi

[ -r "$ORATAB" ] || { log "ERROR $ORATAB not readable; nothing to do"; exit 0; }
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

# run_capped <seconds> <command...>: run in the background and wait at most <seconds>.
# Returns the command's status, or 124 if it is still running (it is NOT killed).
run_capped() {
  local secs=$1 pid end
  shift
  "$@" &
  pid=$!
  end=$((SECONDS + secs))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$end" ] || return 124
    sleep 1
  done
  wait "$pid"
}
# wait_down <sid> <seconds>: true once the instance is gone
wait_down() {
  local end=$((SECONDS + $2))
  while running "$1"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

stop_db() {
  local sid=$1 home=$2
  if ! running "$sid"; then log "$sid: not running"; return 0; fi
  log "$sid: shutdown immediate (max ${SHUTDOWN_TIMEOUT}s)"
  run_capped "$SHUTDOWN_TIMEOUT" sql "$home" "$sid" "shutdown immediate"
  if wait_down "$sid" 5; then log "$sid: stopped cleanly"; return 0; fi
  log "$sid: WARNING immediate did not finish; shutdown abort (instance recovery on next start)"
  run_capped "$ABORT_MAX" sql "$home" "$sid" "shutdown abort" || log "$sid: WARNING shutdown abort did not complete"
  if wait_down "$sid" "$ABORT_SETTLE_MAX"; then log "$sid: stopped (aborted)"; return 0; fi
  log "$sid: ERROR still running after abort"
}

start_db() {
  local sid=$1 home=$2
  if running "$sid"; then log "$sid: already running"; return 0; fi
  log "$sid: startup"
  sql "$home" "$sid" "startup" || true
  # sqlplus can exit 0 on a failed STARTUP, so check the instance itself
  if running "$sid"; then log "$sid: started"; else log "$sid: ERROR startup failed"; fi
}

lsnrctl_capped() {  # lsnrctl_capped <seconds> <lsnrctl args...>
  local secs=$1; shift
  run_capped "$secs" ora_env "$LISTENER_HOME" "${SIDS[0]}" lsnrctl "$@" >/dev/null 2>&1
}
listener() {  # listener start|stop
  if lsnrctl_capped "$LSNR_STATUS_MAX" status "$LISTENER_NAME"; then
    [ "$1" = stop ] || { log "listener $LISTENER_NAME: already running"; return 0; }
  else
    [ "$1" = start ] || { log "listener $LISTENER_NAME: not running"; return 0; }
  fi
  log "listener $LISTENER_NAME: $1"
  lsnrctl_capped "$LSNR_STOP_MAX" "$1" "$LISTENER_NAME" || log "listener: WARNING $1 failed or timed out"
}

case "${1:-}" in
  stop)
    listener stop
    pids=()
    for i in "${!SIDS[@]}"; do stop_db "${SIDS[$i]}" "${HOMES[$i]}" & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p"; done
    ;;
  start)
    listener start
    for i in "${!SIDS[@]}"; do start_db "${SIDS[$i]}" "${HOMES[$i]}"; done
    ;;
  status)
    for sid in "${SIDS[@]}"; do
      if running "$sid"; then log "$sid: running"; else log "$sid: down"; fi
    done
    ;;
  *) echo "usage: $0 start|stop|status" >&2; exit 2 ;;
esac
exit 0
