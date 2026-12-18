#!/bin/bash
# systemd can only stop Tomcat cleanly at reboot if systemd started it. This never
# starts or stops Tomcat itself; it tells you if a one-time switch-over is needed.
set -euo pipefail
if [ "$(systemctl is-active tomcat.service || true)" = active ]; then
  echo "tomcat post-hook: tomcat.service active"; exit 0
fi
if pgrep -f 'org.apache.catalina.startup.Bootstrap' >/dev/null; then
  # shellcheck source=/dev/null
  . /etc/safe-restart/tomcat.env
  echo "tomcat post-hook: WARNING Tomcat is running OUTSIDE systemd (started by startup.sh)."
  echo "  The next reboot will kill it instead of stopping it cleanly. Switch over once,"
  echo "  in a quiet moment (a few seconds of downtime):"
  echo "    sudo $CATALINA_HOME/bin/shutdown.sh   # as whichever user started it"
  echo "    sudo systemctl start tomcat && sleep 15 && systemctl is-active tomcat"
  echo "  If that doesn't say 'active', bring it back the old way ($CATALINA_HOME/bin/startup.sh)"
  echo "  and check: journalctl -u tomcat -n 50"
  echo "  From then on use systemctl start/stop/restart tomcat, not startup.sh/shutdown.sh."
else
  echo "tomcat post-hook: Tomcat not running; tomcat.service will start it at next boot (or: sudo systemctl start tomcat)"
fi
