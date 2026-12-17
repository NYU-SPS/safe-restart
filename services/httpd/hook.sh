#!/bin/bash
# Fails the install if the Apache config is broken, before anything is enabled.
set -euo pipefail
apachectl configtest
sig=$(systemctl show httpd -p KillSignal --value 2>/dev/null || echo "?")
[ "$sig" = "28" ] || echo "httpd hook: WARNING KillSignal is $sig, not 28 (SIGWINCH); stops will not be graceful"
