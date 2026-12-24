#!/usr/bin/env bash
# terraform with the S3 backend configured from the environment.
#   scripts/tf.sh <plan|apply|output|...> [args...]
# Needs TF_STATE_BUCKET (automotive-workshop-infra-k8s scripts/bootstrap-state.sh) and the
# Learner Lab credentials.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/terraform"
region="${AWS_REGION:-us-east-1}"

terraform -chdir="$dir" init -input=false -reconfigure \
  -backend-config="bucket=${TF_STATE_BUCKET:?set TF_STATE_BUCKET}" \
  -backend-config="key=infra-db/database.tfstate" \
  -backend-config="region=$region" \
  -backend-config="use_lockfile=true" >/dev/null

command="${1:?missing terraform command (plan, apply, output...)}"; shift
case "$command" in
  plan|apply|destroy|import|refresh)
    terraform -chdir="$dir" "$command" -var="aws_region=$region" -var="state_bucket=$TF_STATE_BUCKET" "$@" ;;
  *) terraform -chdir="$dir" "$command" "$@" ;;
esac
