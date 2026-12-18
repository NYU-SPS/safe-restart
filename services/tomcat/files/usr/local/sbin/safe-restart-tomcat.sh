#!/bin/bash
# Started by tomcat.service. Variables come from /etc/safe-restart/tomcat.env.
# Your $CATALINA_BASE/bin/setenv.sh (JAVA_OPTS, CATALINA_OPTS, ...) is still honoured by catalina.sh.
set -eu
: "${CATALINA_HOME:?CATALINA_HOME not set in /etc/safe-restart/tomcat.env}"
export CATALINA_BASE="${CATALINA_BASE:-$CATALINA_HOME}"
unset CATALINA_PID   # not needed: systemd tracks the JVM itself
exec "$CATALINA_HOME/bin/catalina.sh" run
