#!/bin/bash
# resin.service ExecStart / ExecStop for Resin 2.1. Variables come from /etc/safe-restart/resin.env:
#   RESIN_HOME (required), RESIN_USER (default root), RESIN_PID (default $RESIN_HOME/httpd.pid),
#   JAVA_HOME, and the environment the JVM needs (e.g. AWS_SECRET_JDBC_REGION).
# `start` runs httpd.sh start, waits for wrapper.pl's pid file (it forks twice before writing it)
# and copies that pid to $MAINPID_FILE, the unit's PIDFile=, so systemd tracks wrapper.pl exactly.
# `stop` always exits 0 and caps its own wait (STOP_CMD_MAX + STOP_WAIT_MAX) below the unit's
# TimeoutStopSec; whatever is still running after that, systemd stops with SIGTERM.
set -u
# httpd.sh stop, then wait this long for Resin's processes to exit. wrapper.pl gives the JVM
# $kill_time (60 s in Resin 2.1's wrapper.pl) to exit cleanly before forcing it, so wait past that.
STOP_CMD_MAX=20
STOP_WAIT_MAX=75
START_WAIT_MAX=30
MAINPID_FILE=/run/safe-restart-resin/wrapper.pid
MATCH='com\.caucho\.server\.http\.HttpServer'   # on both wrapper.pl's and the JVM's command line

log() { echo "safe-restart-resin: $*"; }
running() { pgrep -f "$MATCH" >/dev/null 2>&1; }
# Command prefix to run as RESIN_USER
as_user=()
if [ -n "${RESIN_USER:-}" ] && [ "$RESIN_USER" != root ]; then as_user=(runuser -u "$RESIN_USER" --); fi
if [ -n "${JAVA_HOME:-}" ]; then export JAVA_HOME PATH="$JAVA_HOME/bin:$PATH"; fi

case "${1:-}" in
  start)
    : "${RESIN_HOME:?RESIN_HOME not set in /etc/safe-restart/resin.env}"
    if running; then
      log "ERROR Resin is already running outside resin.service (started by httpd.sh?). Not starting a"
      log "  second copy. Stop it first: $RESIN_HOME/bin/httpd.sh stop, then systemctl start resin"
      exit 1
    fi
    # A pid file left behind by an unclean shutdown can point at an unrelated process now
    pidfile="${RESIN_PID:-$RESIN_HOME/httpd.pid}"
    if [ -f "$pidfile" ]; then
      log "removing stale $pidfile (Resin is not running)"
      rm -f "$pidfile"
    fi
    cd "$RESIN_HOME" || exit 1
    ${as_user[@]+"${as_user[@]}"} "$RESIN_HOME/bin/httpd.sh" start </dev/null
    rc=$?
    if [ "$rc" -ne 0 ]; then log "ERROR httpd.sh start exited $rc; see $RESIN_HOME/log/stderr.log"; exit "$rc"; fi
    waited=0
    while [ "$waited" -lt "$START_WAIT_MAX" ]; do
      pid=""; [ -f "$pidfile" ] && pid=$(tr -dc 0-9 < "$pidfile")
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "$pid" > "$MAINPID_FILE"
        log "started (wrapper.pl pid $pid)"
        exit 0
      fi
      sleep 1; waited=$((waited + 1))
    done
    log "ERROR wrapper.pl did not write a live pid to $pidfile within ${START_WAIT_MAX}s; see $RESIN_HOME/log/stderr.log"
    exit 1
    ;;
  stop)
    if [ -z "${RESIN_HOME:-}" ]; then log "RESIN_HOME not set; leaving the stop to systemd"; exit 0; fi
    cd "$RESIN_HOME" 2>/dev/null || cd /
    to=(); if command -v timeout >/dev/null; then to=(timeout "$STOP_CMD_MAX"); fi
    log "httpd.sh stop"
    ${to[@]+"${to[@]}"} ${as_user[@]+"${as_user[@]}"} "$RESIN_HOME/bin/httpd.sh" stop </dev/null \
      || log "WARNING httpd.sh stop exited $? (systemd will SIGTERM what is left)"
    waited=0
    while running && [ "$waited" -lt "$STOP_WAIT_MAX" ]; do sleep 1; waited=$((waited + 1)); done
    if running; then log "still running after ${waited}s; systemd will SIGTERM what is left"
    else log "stopped after ${waited}s"; fi
    exit 0
    ;;
  *) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
