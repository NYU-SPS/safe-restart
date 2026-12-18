#!/bin/bash
# systemd can only stop Resin cleanly at reboot if systemd started it. This never starts or
# stops Resin itself; it tells you if a one-time switch-over is needed.
set -euo pipefail
if [ "$(systemctl is-active resin.service || true)" = active ]; then
  echo "resin post-hook: resin.service active"; exit 0
fi
# shellcheck source=/dev/null
. /etc/safe-restart/resin.env
if pgrep -f 'com\.caucho\.server\.http\.HttpServer' >/dev/null; then
  echo "resin post-hook: WARNING Resin is running OUTSIDE systemd (started by httpd.sh or your start script)."
  echo "  The next reboot will kill it instead of stopping it cleanly. Switch over once,"
  echo "  in a quiet moment (about a minute of downtime):"
  echo "    sudo $RESIN_HOME/bin/httpd.sh stop"
  echo "    while pgrep -f com.caucho.server.http.HttpServer >/dev/null; do sleep 2; done   # wait until it's gone"
  echo "    sudo systemctl start resin && sleep 30 && systemctl is-active resin"
  echo "  Then load a page that reads from the database (this checks the AWS settings in resin.env)."
  echo "  If it doesn't work, start it the old way again and check: journalctl -u resin -n 50,"
  echo "  $RESIN_HOME/log/stderr.log and /etc/safe-restart/resin.env"
  echo "  From then on use systemctl start/stop/restart resin, not httpd.sh or the old start script."
else
  echo "resin post-hook: Resin not running; resin.service will start it at next boot (or: sudo systemctl start resin)"
fi
