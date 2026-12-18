#!/bin/bash
# Puts Jenkins in quiet mode (no new builds) and waits for running builds to finish,
# up to MAX_WAIT_SECONDS. Always exits 0 so it never blocks a shutdown.
set -u
CONF=/etc/safe-restart/jenkins.env
# shellcheck source=/dev/null
[ -r "$CONF" ] && . "$CONF"
URL="${JENKINS_URL:-http://127.0.0.1:8080}"
MAX_WAIT="${MAX_WAIT_SECONDS:-600}"
# Worst case is about MAX_WAIT_CAP + 40s of curl/sleep; with Jenkins' own shutdown after it,
# that must fit in TimeoutStopSec (15min) in jenkins.service.d/10-safe-restart.conf.
# tests/render-test.sh checks this.
MAX_WAIT_CAP=720
log() { echo "jenkins-quietdown: $*"; }
case "$MAX_WAIT" in ''|*[!0-9]*) log "MAX_WAIT_SECONDS='$MAX_WAIT' is not a number; using 600"; MAX_WAIT=600 ;; esac
if [ "$MAX_WAIT" -gt "$MAX_WAIT_CAP" ]; then
  log "MAX_WAIT_SECONDS=$MAX_WAIT capped to $MAX_WAIT_CAP (unit stop limit)"; MAX_WAIT=$MAX_WAIT_CAP
fi

if [ -z "${JENKINS_USER:-}" ] || [ -z "${JENKINS_API_TOKEN:-}" ]; then
  log "no credentials in $CONF; skipping quiet-down"; exit 0
fi
# Credentials go through a curl config on a file descriptor so they never show in `ps`
jcurl() { curl -fsS -m 10 -K <(printf 'user = "%s:%s"\n' "$JENKINS_USER" "$JENKINS_API_TOKEN") "$@"; }

jcurl -o /dev/null "$URL/api/json" 2>/dev/null || { log "Jenkins not reachable; skipping"; exit 0; }
jcurl -o /dev/null -X POST "$URL/quietDown" && log "quiet mode enabled"

end=$((SECONDS + MAX_WAIT))
while [ "$SECONDS" -lt "$end" ]; do
  busy=$(jcurl "$URL/computer/api/json?tree=busyExecutors" 2>/dev/null \
         | sed -n 's/.*"busyExecutors":\([0-9]*\).*/\1/p')
  if [ -z "$busy" ]; then log "cannot read executor status; proceeding"; exit 0; fi
  if [ "$busy" -eq 0 ]; then log "no running builds; proceeding"; exit 0; fi
  log "$busy executor(s) busy; waiting..."
  sleep 10
done
log "waited ${MAX_WAIT}s; proceeding with shutdown anyway"
exit 0
