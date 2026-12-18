#!/bin/bash
# Preflight for tarball Tomcat. Runs before any file changes; fails with fix-it steps
# instead of guessing. Writes only /etc/safe-restart/tomcat.env.
set -euo pipefail
die()  { echo "tomcat hook: ERROR $*" >&2; exit 1; }
warn() { echo "tomcat hook: WARNING $*"; }
ENV_FILE=/etc/safe-restart/tomcat.env

# 1. A hand-written/packaged tomcat.service is refused by install.sh itself (before hooks run).
#    Here: a second unit that also starts Tomcat
for u in $(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}' | grep -E '^tomcat.+\.service$' || true); do
  if [ "$(systemctl is-enabled "$u" 2>/dev/null)" = enabled ]; then die "$u is enabled and would also start Tomcat; disable it first"; fi
done

# 2. Where is Tomcat? Keep an existing env file; otherwise detect it.
running_home=$(pgrep -af 'org.apache.catalina.startup.Bootstrap' 2>/dev/null \
               | grep -o -- '-Dcatalina.home=[^ ]*' | head -1 | cut -d= -f2 || true)
if [ ! -f "$ENV_FILE" ]; then
  # Our standard location is /usr/local/tomcat; a running JVM's catalina.home wins if different.
  home="$running_home"
  if [ -z "$home" ] && [ -x /usr/local/tomcat/bin/catalina.sh ]; then home=/usr/local/tomcat; fi
  [ -n "$home" ] || die "can't find the Tomcat directory. Create $ENV_FILE with at least:
  CATALINA_HOME=/path/to/apache-tomcat-9.x"
  java_home=""
  if command -v java >/dev/null; then java_home=$(dirname "$(dirname "$(readlink -f "$(command -v java)")")"); fi
  install -d -m 755 /etc/safe-restart
  cat > "$ENV_FILE" <<EOT
# Used by tomcat.service (safe-restart). Edit here, not in the unit.
CATALINA_HOME=$home
# Set if webapps/conf live outside CATALINA_HOME:
#CATALINA_BASE=$home
JAVA_HOME=$java_home
EOT
  chmod 644 "$ENV_FILE"
  echo "tomcat hook: wrote $ENV_FILE (CATALINA_HOME=$home) — check it"
fi
# shellcheck source=/dev/null
. "$ENV_FILE"
[ -x "${CATALINA_HOME:-}/bin/catalina.sh" ] || die "no executable catalina.sh under CATALINA_HOME='${CATALINA_HOME:-}' (fix $ENV_FILE)"
base="${CATALINA_BASE:-$CATALINA_HOME}"
if [ -n "${JAVA_HOME:-}" ] && [ ! -x "$JAVA_HOME/bin/java" ]; then die "JAVA_HOME=$JAVA_HOME has no bin/java (fix $ENV_FILE)"; fi

# 3. Runs as user 'tomcat' — tarball installs are often owned by (or run as) root
id tomcat >/dev/null 2>&1 || die "no 'tomcat' user. Create one and give it the install:
  sudo useradd -r -M -d $CATALINA_HOME -s /sbin/nologin tomcat
  sudo chown -R tomcat:tomcat $base/{logs,temp,work,webapps,conf}
  sudo chgrp -R tomcat $CATALINA_HOME/bin $CATALINA_HOME/lib && sudo chmod -R g+rX $CATALINA_HOME/bin $CATALINA_HOME/lib"
for d in logs temp work webapps; do
  [ -d "$base/$d" ] || continue
  runuser -u tomcat -- test -w "$base/$d" || die "user tomcat can't write $base/$d. Fix with:
  sudo chown -R tomcat:tomcat $base/{logs,temp,work,webapps,conf}"
done
runuser -u tomcat -- test -r "$base/conf/server.xml" || die "user tomcat can't read $base/conf/server.xml"
# ...and must be able to run bin/*.sh and read bin/*.jar and lib/ (root-owned 750/700 is common)
readfix="sudo chgrp -R tomcat $CATALINA_HOME/bin $CATALINA_HOME/lib && sudo chmod -R g+rX $CATALINA_HOME/bin $CATALINA_HOME/lib"
for f in bin/catalina.sh bin/setclasspath.sh; do
  [ -e "$CATALINA_HOME/$f" ] || continue
  runuser -u tomcat -- test -r "$CATALINA_HOME/$f" -a -x "$CATALINA_HOME/$f" \
    || die "user tomcat can't run $CATALINA_HOME/$f (systemd would fail with 'Permission denied', status 126). Fix with:
  $readfix"
done
for f in bin/bootstrap.jar bin/tomcat-juli.jar lib; do
  [ -e "$CATALINA_HOME/$f" ] || continue
  runuser -u tomcat -- test -r "$CATALINA_HOME/$f" || die "user tomcat can't read $CATALINA_HOME/$f. Fix with:
  $readfix"
done
# End-to-end: what systemd will run, as tomcat, with tomcat.env. `version` prints the version and
# exits; it doesn't start a server or touch the running one. Catches SELinux, setenv.sh, Java problems.
if ! out=$(cd / && timeout 60 runuser -u tomcat -- env CATALINA_HOME="$CATALINA_HOME" CATALINA_BASE="$base" \
             ${JAVA_HOME:+JAVA_HOME="$JAVA_HOME"} "$CATALINA_HOME/bin/catalina.sh" version </dev/null 2>&1); then
  die "as user tomcat, '$CATALINA_HOME/bin/catalina.sh version' failed, so tomcat.service would too:
$(tail -5 <<< "$out" | sed 's/^/    /')
  Check file permissions (namei -l $CATALINA_HOME/bin/catalina.sh), SELinux (getenforce), setenv.sh and JAVA_HOME."
fi

# 4. Other ways Tomcat may be started at boot
if grep -qs 'startup.sh\|catalina.sh' /etc/rc.d/rc.local /etc/rc.local; then
  warn "rc.local starts Tomcat; remove that line or it will start twice"
fi
for u in root tomcat; do
  if grep -q 'startup.sh\|catalina.sh' <<< "$(crontab -l -u "$u" 2>/dev/null || true)"; then
    warn "$u's crontab starts Tomcat; remove that entry or it will start twice"
  fi
done
