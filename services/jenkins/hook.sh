#!/bin/bash
# Runs on the host during install (live installs only). Writes /etc/safe-restart/jenkins.env.
# Credentials come from SSM Parameter Store if the role sets JENKINS_SSM_PREFIX;
# otherwise an existing env file is kept, or a blank template is created.
set -euo pipefail
ENV_FILE=/etc/safe-restart/jenkins.env
install -d -m 700 /etc/safe-restart

user=""; token=""
if [ -n "${JENKINS_SSM_PREFIX:-}" ] && command -v aws >/dev/null; then
  user=$(aws ssm get-parameter --name "$JENKINS_SSM_PREFIX/user" \
           --query Parameter.Value --output text 2>/dev/null || true)
  token=$(aws ssm get-parameter --name "$JENKINS_SSM_PREFIX/api-token" --with-decryption \
           --query Parameter.Value --output text 2>/dev/null || true)
fi

if [ -n "$user" ] && [ -n "$token" ]; then
  umask 077
  cat > "$ENV_FILE" <<EOT
# Written by safe-restart from SSM $JENKINS_SSM_PREFIX — changes here are overwritten on deploy.
JENKINS_URL=${JENKINS_URL:-http://127.0.0.1:8080}
JENKINS_USER=$user
JENKINS_API_TOKEN=$token
MAX_WAIT_SECONDS=${JENKINS_MAX_WAIT_SECONDS:-600}
EOT
  echo "jenkins hook: credentials loaded from SSM"
elif [ ! -f "$ENV_FILE" ]; then
  umask 077
  cat > "$ENV_FILE" <<'EOT'
# Jenkins user with Overall/Manage (or Administer) permission + its API token.
# Blank = skip quiet-down (Jenkins just gets a normal SIGTERM).
JENKINS_URL=http://127.0.0.1:8080
JENKINS_USER=
JENKINS_API_TOKEN=
MAX_WAIT_SECONDS=600
EOT
  echo "jenkins hook: WARNING no credentials; quiet-down disabled until $ENV_FILE is filled in"
else
  echo "jenkins hook: keeping existing $ENV_FILE"
fi
chown root:root "$ENV_FILE"; chmod 600 "$ENV_FILE"
