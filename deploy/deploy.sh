#!/bin/bash
# Push safe-restart to servers via SSM Run Command. Runs on YOUR machine (or CI).
#
#   deploy/deploy.sh <role>                      all instances tagged $ROLE_TAG_KEY=<role>
#   deploy/deploy.sh <role> -i i-0abc,i-0def     specific instances (canary)
#   deploy/deploy.sh <role> --dry-run            show what would happen
#
# Packages the COMMITTED tree (git archive HEAD), uploads it to S3, then runs
# install.sh <role> on each target. Refuses to deploy with uncommitted changes.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "deploy: $*" >&2; exit 1; }

[ -f deploy/config.env ] || die "copy deploy/config.env.example to deploy/config.env first"
# shellcheck source=/dev/null
. deploy/config.env

ROLE=""; IDS=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    -i|--instances) IDS="${2:?}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) ROLE="$1"; shift ;;
  esac
done
[ -n "$ROLE" ] || die "usage: deploy.sh <role> [-i ids] [--dry-run]"
[ -f "roles/$ROLE.role" ] || die "no such role: $ROLE"
[ -z "$(git status --porcelain)" ] || die "uncommitted changes; commit first so deploys are traceable"

REV=$(git rev-parse --short HEAD)
VER="$(cat VERSION)-$REV"
KEY="$BUNDLE_PREFIX/safe-restart-$VER.tgz"
URI="s3://$BUNDLE_BUCKET/$KEY"

if [ -n "$IDS" ]; then
  IFS=, read -r -a ID_LIST <<< "$IDS"
  TARGETS=(--instance-ids "${ID_LIST[@]}")
  WHO="instances $IDS"
else
  TARGETS=(--targets "Key=tag:$ROLE_TAG_KEY,Values=$ROLE")
  WHO="all instances tagged $ROLE_TAG_KEY=$ROLE"
fi

# Commands run on the host as root. No double quotes inside (they go into JSON).
CMDS=(
  "set -euo pipefail"
  "d=\$(mktemp -d)"
  "trap 'rm -rf \$d' EXIT"
  "aws s3 cp --only-show-errors --region $AWS_REGION $URI \$d/b.tgz"
  "tar -xzf \$d/b.tgz -C \$d"
  "echo $VER > \$d/VERSION"
  "\$d/install.sh $ROLE"
)
PARAMS=$(printf '"%s",' "${CMDS[@]}"); PARAMS="{\"commands\":[${PARAMS%,}],\"executionTimeout\":[\"600\"]}"

echo "Role:     $ROLE"
echo "Version:  $VER"
echo "Bundle:   $URI"
echo "Targets:  $WHO"
if [ "$DRY" -eq 1 ]; then
  echo "Commands:"; printf '  %s\n' "${CMDS[@]}"
  # shellcheck disable=SC2016  # backticks are JMESPath, not shell
  [ -z "$IDS" ] && aws ec2 describe-instances --region "$AWS_REGION" \
      --filters "Name=tag:$ROLE_TAG_KEY,Values=$ROLE" "Name=instance-state-name,Values=running" \
      --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value]' --output text
  exit 0
fi

mkdir -p build
git archive --format=tar.gz -o "build/safe-restart-$VER.tgz" HEAD
aws s3 cp --only-show-errors --region "$AWS_REGION" "build/safe-restart-$VER.tgz" "$URI"

CMD_ID=$(aws ssm send-command --region "$AWS_REGION" \
  --document-name AWS-RunShellScript \
  "${TARGETS[@]}" \
  --max-concurrency "$MAX_CONCURRENCY" --max-errors "$MAX_ERRORS" \
  --comment "safe-restart $ROLE $VER" \
  --parameters "$PARAMS" \
  --query Command.CommandId --output text)

echo "SSM command: $CMD_ID   (waiting for results...)"
while :; do
  st=$(aws ssm list-commands --region "$AWS_REGION" --command-id "$CMD_ID" --query 'Commands[0].Status' --output text)
  case "$st" in Pending|InProgress) sleep 5 ;; *) break ;; esac
done
echo "Overall: $st"
aws ssm list-command-invocations --region "$AWS_REGION" --command-id "$CMD_ID" --details \
  --query 'CommandInvocations[].[InstanceId,Status,CommandPlugins[0].Output]' --output text
[ "$st" = "Success" ]
