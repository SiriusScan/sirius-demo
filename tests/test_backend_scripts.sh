#!/bin/bash
# Shell-level tests for backend bootstrap, adoption, and the deploy plan guard.
# AWS and Terraform are replaced with fixtures on PATH. No network calls.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../scripts/lib/demo-backend.sh
source "$ROOT/scripts/lib/demo-backend.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [ "$actual" != "$expected" ]; then
    fail "${label}: expected [${expected}] got [${actual}]"
  fi
}

load_backend_config
assert_eq "$TF_STATE_BUCKET" "sirius-demo-tfstate-463192224457" "parsed bucket"
assert_eq "$TF_STATE_KEY" "demo/terraform.tfstate" "parsed key"
assert_eq "$TF_STATE_REGION" "us-west-2" "parsed region"
assert_eq "$TF_LOCK_TABLE" "sirius-demo-tflock" "parsed table"

backend_is_protected bucket "$TF_STATE_BUCKET" || fail "configured bucket should be protected"
backend_is_protected bucket "sirius-demo-tfstate-000" || fail "state bucket prefix should be protected"
if backend_is_protected bucket "sirius-demo-logs"; then
  fail "unrelated bucket was protected"
fi
backend_is_protected table "sirius-demo-tflock" || fail "lock table should be protected"
if backend_is_protected table "some-other-table"; then
  fail "unrelated table was protected"
fi

if (assert_safe_to_delete bucket "$TF_STATE_BUCKET"); then
  fail "assert_safe_to_delete allowed the state bucket"
fi
if (assert_safe_to_delete table "$TF_LOCK_TABLE"); then
  fail "assert_safe_to_delete allowed the lock table"
fi

for file in \
  "$ROOT/scripts/cleanup-aws-resources.sh" \
  "$ROOT/scripts/sweep-orphaned-demo-resources.sh" \
  "$ROOT/.github/workflows/cleanup.yml" \
  "$ROOT/.github/workflows/deploy-demo.yml"
do
  if grep -E 'delete-bucket|delete-table|s3 rb|s3api delete-bucket|dynamodb delete-table' "$file"; then
    fail "${file} contains a Terraform backend deletion"
  fi
done

# cleanup.sh must refuse to start when the backend guard is not active.
# The real guard is active, so this only checks the script contains the check
# and does not call the destructive cleanup when protection would fail.
grep -q 'backend_is_protected' "$ROOT/scripts/cleanup-aws-resources.sh" || fail "cleanup missing backend guard"
grep -q 'backend_is_protected' "$ROOT/scripts/sweep-orphaned-demo-resources.sh" || fail "sweep missing backend guard"

make_fake_aws() {
  local bin="$1"
  cat >"$bin/aws" <<'EOF'
#!/bin/bash
echo "$*" >> "${AWS_LOG:?}"
joined="$*"
if [[ "$joined" == *head-bucket* ]]; then
  if [ "${FAKE_BUCKET:-missing}" = "present" ]; then
    exit 0
  fi
  echo "An error occurred (404) when calling the HeadBucket operation: Not Found" >&2
  exit 254
fi
if [[ "$joined" == *describe-table* ]]; then
  if [[ "$joined" == *DeletionProtectionEnabled* ]]; then
    echo "${FAKE_PROTECTION:-True}"
    exit 0
  fi
  if [[ "$joined" == *TableArn* ]]; then
    echo "arn:aws:dynamodb:us-west-2:463192224457:table/sirius-demo-tflock"
    exit 0
  fi
  if [ "${FAKE_TABLE:-missing}" = "present" ]; then
    echo "ACTIVE"
    exit 0
  fi
  echo "An error occurred (ResourceNotFoundException) when calling the DescribeTable operation" >&2
  exit 254
fi
if [[ "$joined" == *list-hosted-zones-by-name* ]]; then
  printf '%s\n' "/hostedzone/Z123"
  exit 0
fi
if [[ "$joined" == *list-resource-record-sets* ]]; then
  printf '%s\n' "${FAKE_DNS_IP:-203.0.113.10}"
  exit 0
fi
if [[ "$joined" == *describe-instances* ]]; then
  if [[ "$joined" == *instance-ids* ]]; then
    printf '%s\n' "arn:aws:iam::463192224457:instance-profile/sirius-demo-instance-profile-aaa"
    exit 0
  fi
  if [[ "$joined" == *tag:Name* ]]; then
    echo '{"Reservations":[]}'
    exit 0
  fi
  if [[ "$joined" == *pending,running* && "$joined" != *stopped* ]]; then
    if [ "${FAKE_RUNNING:-1}" = "1" ]; then
      echo "i-live"
    fi
    exit 0
  fi
  cat <<'JSON'
{"Reservations":[{"Instances":[{"InstanceId":"i-live","State":{"Name":"running"},"PublicIpAddress":"203.0.113.10","KeyName":"sirius-demo-key","IamInstanceProfile":{"Arn":"arn:aws:iam::463192224457:instance-profile/sirius-demo-instance-profile-aaa"},"SecurityGroups":[{"GroupId":"sg-live","GroupName":"sirius-demo-sg-aaaabbbbccccddddeeeeffff"}],"Tags":[{"Key":"Project","Value":"SiriusDemo"},{"Key":"Name","Value":"sirius-demo"}]}]}]}
JSON
  exit 0
fi
if [[ "$joined" == *describe-addresses* ]]; then
  cat <<'JSON'
{"Addresses":[{"AllocationId":"eipalloc-live","AssociationId":"eipassoc-live","PublicIp":"203.0.113.10","InstanceId":"i-live"}]}
JSON
  exit 0
fi
if [[ "$joined" == *describe-key-pairs* ]]; then
  echo "sirius-demo-key"
  exit 0
fi
if [[ "$joined" == *get-instance-profile* ]]; then
  if [[ "$joined" == *RoleName* ]]; then
    printf '%s\n' "sirius-demo-instance-role-aaa"
  else
    printf '%s\n' "None"
  fi
  exit 0
fi
if [[ "$joined" == *list-attached-role-policies* ]]; then
  echo '["arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore","arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"]'
  exit 0
fi
if [[ "$joined" == *list-role-policies* && "$joined" != *delete-role-policy* ]]; then
  echo '["sirius-demo-ssm-parameters-bbb"]'
  exit 0
fi
exit 0
EOF
  chmod +x "$bin/aws"
}

make_fake_terraform() {
  local bin="$1"
  cat >"$bin/terraform" <<'EOF'
#!/bin/bash
echo "$*" >> "${TF_LOG:?}"
if [[ "$*" == *\ import\ * ]]; then
  args=("$@")
  printf '%s\n' "${args[$((${#args[@]} - 2))]}" >> "${TF_IMPORTED:?}"
  exit 0
fi
if [[ "$*" == *state\ list* ]]; then
  if [ "${MOCK_HAS_INSTANCE:-}" = "1" ]; then
    echo "aws_instance.demo"
  fi
  if [ -f "${TF_IMPORTED:-}" ]; then
    cat "$TF_IMPORTED"
  fi
  exit 0
fi
if [[ "$*" == *show* && "$*" == *-json* ]]; then
  cat "${MOCK_PLAN_JSON:?}"
  exit 0
fi
exit 0
EOF
  chmod +x "$bin/terraform"
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
export PATH="$tmpdir:$PATH"
export AWS_LOG="$tmpdir/aws.log"
export TF_LOG="$tmpdir/tf.log"
export TF_IMPORTED="$tmpdir/imported.txt"
export DEMO_REPO_ROOT="$ROOT"
: >"$AWS_LOG"
: >"$TF_LOG"
: >"$TF_IMPORTED"

make_fake_aws "$tmpdir"
make_fake_terraform "$tmpdir"

echo "test: ensure creates a missing backend"
FAKE_BUCKET=missing FAKE_TABLE=missing "$ROOT/scripts/ensure-terraform-backend.sh" >/dev/null
grep -q "create-bucket" "$AWS_LOG" || fail "missing bucket was not created"
grep -q "LocationConstraint=us-west-2" "$AWS_LOG" || fail "bucket was not created in us-west-2"
grep -q "put-bucket-versioning" "$AWS_LOG" || fail "versioning was not enabled"
grep -q "put-bucket-encryption" "$AWS_LOG" || fail "encryption was not enabled"
grep -q "put-public-access-block" "$AWS_LOG" || fail "public access block was not set"
grep -q "put-bucket-lifecycle-configuration" "$AWS_LOG" || fail "lifecycle was not set"
grep -q "put-bucket-policy" "$AWS_LOG" || fail "delete protection policy was not set"
grep -q "create-table" "$AWS_LOG" || fail "lock table was not created"
grep -q "deletion-protection-enabled" "$AWS_LOG" || fail "table deletion protection was not requested"
grep -q "update-continuous-backups" "$AWS_LOG" || fail "point-in-time recovery was not enabled"
if grep -q "delete-bucket" "$AWS_LOG"; then
  fail "ensure deleted a bucket"
fi

echo "test: ensure is idempotent when the backend exists"
: >"$AWS_LOG"
FAKE_BUCKET=present FAKE_TABLE=present FAKE_PROTECTION=True \
  "$ROOT/scripts/ensure-terraform-backend.sh" >/dev/null
if grep -q "create-bucket" "$AWS_LOG"; then
  fail "existing bucket was created again"
fi
if grep -q "create-table" "$AWS_LOG"; then
  fail "existing table was created again"
fi
grep -q "put-bucket-versioning" "$AWS_LOG" || fail "existing bucket settings were not reconciled"
grep -q "update-continuous-backups" "$AWS_LOG" || fail "existing table PITR was not reconciled"

echo "test: check reports presence without creating anything"
: >"$AWS_LOG"
status="$(FAKE_BUCKET=present FAKE_TABLE=present "$ROOT/scripts/ensure-terraform-backend.sh" check)"
printf '%s\n' "$status" | grep -qx "bucket=present" || fail "check bucket: $status"
printf '%s\n' "$status" | grep -qx "table=present" || fail "check table: $status"
if grep -q "create-bucket\|create-table\|put-bucket" "$AWS_LOG"; then
  fail "check mode mutated the backend"
fi

echo "test: cleanup assertion catches a deleted bucket"
printf 'bucket=present\ntable=present\n' >"$tmpdir/before.txt"
if FAKE_BUCKET=missing FAKE_TABLE=present "$ROOT/scripts/assert-backend-unchanged.sh" "$tmpdir/before.txt" >/dev/null 2>"$tmpdir/assert.err"; then
  fail "backend assertion allowed the state bucket to disappear"
fi
grep -q "removed the Terraform bucket" "$tmpdir/assert.err" || fail "assertion error was not specific"

echo "test: adopt imports the DNS-backed instance and its EIP"
: >"$TF_LOG"
: >"$AWS_LOG"
: >"$TF_IMPORTED"
TF_VAR_vpc_id=vpc-416eeb39 \
TF_VAR_subnet_id=subnet-d31ffe8e \
TF_VAR_public_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTests demo" \
FAKE_DNS_IP=203.0.113.10 \
  "$ROOT/scripts/adopt-demo-resources.sh" >"$tmpdir/adopt.out"
grep -F -q "import -input=false -lock-timeout=5m aws_instance.demo i-live" "$TF_LOG" || fail "instance was not imported: $(cat "$TF_LOG")"
grep -F -q "import -input=false -lock-timeout=5m aws_eip.demo eipalloc-live" "$TF_LOG" || fail "eip was not imported"
grep -F -q "import -input=false -lock-timeout=5m aws_eip_association.demo eipassoc-live" "$TF_LOG" || fail "association was not imported"
grep -F -q "import -input=false -lock-timeout=5m aws_security_group.demo sg-live" "$TF_LOG" || fail "security group was not imported"
grep -F -q "import -input=false -lock-timeout=5m aws_key_pair.demo[0] sirius-demo-key" "$TF_LOG" || fail "key pair was not imported"
grep -F -q "aws_iam_role.demo_instance sirius-demo-instance-role-aaa" "$TF_LOG" || fail "role was not imported"

echo "test: adopt does not import the key pair when SSH is disabled"
: >"$TF_LOG"
: >"$TF_IMPORTED"
TF_VAR_vpc_id=vpc-416eeb39 \
TF_VAR_subnet_id=subnet-d31ffe8e \
TF_VAR_public_key="" \
  "$ROOT/scripts/adopt-demo-resources.sh" >/dev/null
if grep -F -q "aws_key_pair.demo" "$TF_LOG"; then
  fail "key pair was imported without a public key"
fi
grep -q "aws_instance.demo i-live" "$TF_LOG" || fail "instance import was skipped"

echo "test: deploy refuses a plan that replaces the Elastic IP"
rm -f "$TF_IMPORTED"
plan_json="$tmpdir/plan.json"
cat >"$plan_json" <<'EOF'
{"resource_changes":[{"address":"aws_eip.demo","change":{"actions":["delete","create"]}},{"address":"aws_instance.demo","change":{"actions":["delete","create"]}}]}
EOF
: >"$TF_LOG"
set +e
TF_VAR_vpc_id=vpc-416eeb39 TF_VAR_subnet_id=subnet-d31ffe8e MOCK_HAS_INSTANCE=1 MOCK_PLAN_JSON="$plan_json" \
  "$ROOT/scripts/deploy-demo-terraform.sh" >"$tmpdir/deploy.out" 2>"$tmpdir/deploy.err"
deploy_rc=$?
set -e
if [ "$deploy_rc" -eq 0 ]; then
  fail "deploy applied a plan that replaces the EIP"
fi
grep -q "aws_eip.demo" "$tmpdir/deploy.err" || fail "deploy error did not mention the EIP"
if grep -q " apply " "$TF_LOG"; then
  fail "terraform apply ran after the EIP guard failed"
fi
grep -q -- "-replace=aws_instance.demo" "$TF_LOG" || fail "in-state instance was not marked for replacement"

echo "test: deploy applies when the Elastic IP is kept"
cat >"$plan_json" <<'EOF'
{"resource_changes":[{"address":"aws_eip.demo","change":{"actions":["no-op"]}},{"address":"aws_instance.demo","change":{"actions":["delete","create"]}}]}
EOF
: >"$TF_LOG"
TF_VAR_vpc_id=vpc-416eeb39 TF_VAR_subnet_id=subnet-d31ffe8e MOCK_HAS_INSTANCE=1 MOCK_PLAN_JSON="$plan_json" \
  "$ROOT/scripts/deploy-demo-terraform.sh" >"$tmpdir/deploy-ok.out"
grep -q " apply " "$TF_LOG" || fail "safe plan was not applied: $(cat "$TF_LOG")"

echo "test: a fresh state does not pass -replace"
cat >"$plan_json" <<'EOF'
{"resource_changes":[{"address":"aws_eip.demo","change":{"actions":["create"]}}]}
EOF
: >"$TF_LOG"
TF_VAR_vpc_id=vpc-416eeb39 TF_VAR_subnet_id=subnet-d31ffe8e MOCK_HAS_INSTANCE=0 MOCK_PLAN_JSON="$plan_json" \
  "$ROOT/scripts/deploy-demo-terraform.sh" >/dev/null
if grep -q -- "-replace=aws_instance.demo" "$TF_LOG"; then
  fail "replace was requested when no instance is in state"
fi

echo "backend script tests passed"
