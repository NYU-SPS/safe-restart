#!/bin/bash
# Checks the Apache config (including our graceful-stop file) after install. Fails the deploy if broken.
set -euo pipefail
apachectl configtest
sig=$(systemctl show httpd -p KillSignal --value 2>/dev/null || echo "?")
[ "$sig" = "28" ] || echo "httpd hook: WARNING KillSignal is $sig, not 28 (SIGWINCH); stops will not be graceful"
