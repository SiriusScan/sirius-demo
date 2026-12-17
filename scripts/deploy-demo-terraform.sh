#!/bin/bash
# Plan and apply the demo stack.
#
# When aws_instance.demo is already in state, the instance is replaced so a
# scheduled full deploy still boots a fresh host. aws_eip.demo is never
# replaced: the saved plan is rejected if it would destroy that address.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/demo-backend.sh
source "$SCRIPT_DIR/lib/demo-backend.sh"

ROOT="$(demo_repo_root)"
cd "$ROOT"

TERRAFORM_DIR="${TERRAFORM_DIR:-infra/demo}"
PLAN_FILE="${PLAN_FILE:-$(mktemp)}"
PLAN_JSON="${PLAN_JSON:-$(mktemp)}"
trap 'rm -f "$PLAN_FILE" "$PLAN_JSON"' EXIT

: "${TF_VAR_vpc_id:?TF_VAR_vpc_id is required}"
: "${TF_VAR_subnet_id:?TF_VAR_subnet_id is required}"

replace_args=()
if terraform -chdir="$TERRAFORM_DIR" state list | grep -Fxq 'aws_instance.demo'; then
  echo "Replacing aws_instance.demo in state so the full deploy boots the current user data"
  replace_args+=("-replace=aws_instance.demo")
else
  echo "No demo instance is in state; Terraform will create one"
fi

terraform -chdir="$TERRAFORM_DIR" plan \
  -input=false \
  -lock-timeout=5m \
  -out="$PLAN_FILE" \
  "${replace_args[@]}"

terraform -chdir="$TERRAFORM_DIR" show -no-color "$PLAN_FILE" || true
terraform -chdir="$TERRAFORM_DIR" show -json "$PLAN_FILE" >"$PLAN_JSON"
python3 "$ROOT/scripts/assert_plan_preserves_eip.py" "$PLAN_JSON"

terraform -chdir="$TERRAFORM_DIR" apply \
  -input=false \
  -lock-timeout=5m \
  "$PLAN_FILE"

rm -f "$PLAN_FILE" "$PLAN_JSON"
