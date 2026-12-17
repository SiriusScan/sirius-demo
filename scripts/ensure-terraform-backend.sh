#!/bin/bash
# Create the Terraform S3 backend and DynamoDB lock table when they are missing,
# and enforce versioning, encryption, public-access blocking, and deletion protection.
#
# The bucket name, region, state key, and table name come from the backend
# block in infra/demo/main.tf. This script is safe to run on every deploy.
#
# Usage:
#   ./scripts/ensure-terraform-backend.sh          # create and reconcile
#   ./scripts/ensure-terraform-backend.sh check    # print bucket=/table= only

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/demo-backend.sh
source "$SCRIPT_DIR/lib/demo-backend.sh"

load_backend_config

bucket_status() {
  local errfile
  errfile="$(mktemp)"
  if aws s3api head-bucket --bucket "$TF_STATE_BUCKET" --region "$TF_STATE_REGION" 2>"$errfile"; then
    rm -f "$errfile"
    echo present
    return 0
  fi
  local err
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if printf '%s' "$err" | grep -Eqi '404|Not Found|NoSuchBucket|NotFound'; then
    echo missing
    return 0
  fi
  if printf '%s' "$err" | grep -Eqi '301|PermanentRedirect|IllegalLocationConstraint'; then
    echo wrong-region
    return 0
  fi
  if printf '%s' "$err" | grep -Eqi '403|Forbidden|AccessDenied'; then
    echo denied
    return 0
  fi
  echo "Unable to check Terraform state bucket ${TF_STATE_BUCKET}: ${err}" >&2
  return 1
}

table_exists() {
  local errfile
  errfile="$(mktemp)"
  if aws dynamodb describe-table \
    --table-name "$TF_LOCK_TABLE" \
    --region "$TF_STATE_REGION" \
    --query 'Table.TableStatus' \
    --output text >/dev/null 2>"$errfile"; then
    rm -f "$errfile"
    return 0
  fi
  local err
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if printf '%s' "$err" | grep -q 'ResourceNotFoundException'; then
    return 1
  fi
  echo "Unable to check Terraform lock table ${TF_LOCK_TABLE}: ${err}" >&2
  return 2
}

retry() {
  local attempts="$1"
  shift
  local try
  for try in $(seq 1 "$attempts"); do
    if "$@"; then
      return 0
    fi
    if [ "$try" -eq "$attempts" ]; then
      return 1
    fi
    sleep 2
  done
}

create_bucket_if_missing() {
  local status
  status="$(bucket_status)"
  case "$status" in
    present)
      echo "Terraform state bucket already exists: ${TF_STATE_BUCKET}"
      ;;
    missing)
      echo "Creating Terraform state bucket: ${TF_STATE_BUCKET} (${TF_STATE_REGION})"
      local create_err
      create_err="$(mktemp)"
      set +e
      if [ "$TF_STATE_REGION" = "us-east-1" ]; then
        aws s3api create-bucket \
          --bucket "$TF_STATE_BUCKET" \
          --region "$TF_STATE_REGION" 2>"$create_err"
      else
        aws s3api create-bucket \
          --bucket "$TF_STATE_BUCKET" \
          --region "$TF_STATE_REGION" \
          --create-bucket-configuration "LocationConstraint=${TF_STATE_REGION}" 2>"$create_err"
      fi
      local create_rc=$?
      set -e
      if [ "$create_rc" -ne 0 ]; then
        if grep -q 'BucketAlreadyOwnedByYou' "$create_err"; then
          echo "Terraform state bucket is already owned by this account"
        else
          cat "$create_err" >&2
          rm -f "$create_err"
          return 1
        fi
      fi
      rm -f "$create_err"
      ;;
    wrong-region)
      echo "State bucket ${TF_STATE_BUCKET} exists in a different region than ${TF_STATE_REGION}." >&2
      echo "Refusing to create a second bucket. Move or recreate it in ${TF_STATE_REGION}." >&2
      return 1
      ;;
    denied)
      echo "State bucket name ${TF_STATE_BUCKET} is not accessible (403)." >&2
      echo "It may be owned by another account. Refusing to continue." >&2
      return 1
      ;;
    *)
      echo "Unexpected bucket status: ${status}" >&2
      return 1
      ;;
  esac
}

enforce_bucket_settings() {
  echo "Enforcing versioning, encryption, public access block, and lifecycle on ${TF_STATE_BUCKET}"
  retry 8 aws s3api put-bucket-versioning \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --versioning-configuration Status=Enabled

  retry 8 aws s3api put-bucket-encryption \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'

  retry 8 aws s3api put-public-access-block \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  retry 8 aws s3api put-bucket-ownership-controls \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --ownership-controls '{"Rules":[{"ObjectOwnership":"BucketOwnerEnforced"}]}'

  local lifecycle
  lifecycle="$(mktemp)"
  cat >"$lifecycle" <<'EOF'
{
  "Rules": [
    {
      "ID": "expire-noncurrent-terraform-state",
      "Status": "Enabled",
      "Filter": {"Prefix": ""},
      "NoncurrentVersionExpiration": {"NoncurrentDays": 90},
      "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7}
    }
  ]
}
EOF
  retry 8 aws s3api put-bucket-lifecycle-configuration \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --lifecycle-configuration "file://${lifecycle}"
  rm -f "$lifecycle"

  retry 8 aws s3api put-bucket-tagging \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --tagging 'TagSet=[{Key=Project,Value=SiriusDemo},{Key=Environment,Value=demo},{Key=ManagedBy,Value=bootstrap},{Key=Purpose,Value=TerraformState},{Key=Protected,Value=true}]'

  # Deny bucket deletion for every principal, including the deploy credentials.
  # State objects can still be read and written. Removing the bucket later
  # requires deleting this policy statement first.
  local policy
  policy="$(mktemp)"
  cat >"$policy" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyDeleteTerraformStateBucket",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:DeleteBucket",
      "Resource": "arn:aws:s3:::${TF_STATE_BUCKET}"
    },
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::${TF_STATE_BUCKET}",
        "arn:aws:s3:::${TF_STATE_BUCKET}/*"
      ],
      "Condition": {
        "Bool": {"aws:SecureTransport": "false"}
      }
    }
  ]
}
EOF
  retry 8 aws s3api put-bucket-policy \
    --bucket "$TF_STATE_BUCKET" \
    --region "$TF_STATE_REGION" \
    --policy "file://${policy}"
  rm -f "$policy"
}

ensure_lock_table() {
  local exists_rc=0
  table_exists || exists_rc=$?
  if [ "$exists_rc" -eq 2 ]; then
    return 1
  fi
  if [ "$exists_rc" -eq 1 ]; then
    echo "Creating Terraform lock table: ${TF_LOCK_TABLE}"
    aws dynamodb create-table \
      --table-name "$TF_LOCK_TABLE" \
      --region "$TF_STATE_REGION" \
      --attribute-definitions AttributeName=LockID,AttributeType=S \
      --key-schema AttributeName=LockID,KeyType=HASH \
      --billing-mode PAY_PER_REQUEST \
      --deletion-protection-enabled \
      --tags \
        Key=Project,Value=SiriusDemo \
        Key=Environment,Value=demo \
        Key=ManagedBy,Value=bootstrap \
        Key=Purpose,Value=TerraformState \
        Key=Protected,Value=true
  else
    echo "Terraform lock table already exists: ${TF_LOCK_TABLE}"
  fi

  aws dynamodb wait table-exists \
    --table-name "$TF_LOCK_TABLE" \
    --region "$TF_STATE_REGION"

  local protection
  protection="$(aws dynamodb describe-table \
    --table-name "$TF_LOCK_TABLE" \
    --region "$TF_STATE_REGION" \
    --query 'Table.DeletionProtectionEnabled' \
    --output text)"
  if [ "$protection" != "True" ] && [ "$protection" != "true" ]; then
    echo "Enabling deletion protection on ${TF_LOCK_TABLE}"
    aws dynamodb update-table \
      --table-name "$TF_LOCK_TABLE" \
      --region "$TF_STATE_REGION" \
      --deletion-protection-enabled
  fi

  echo "Enabling point-in-time recovery on ${TF_LOCK_TABLE}"
  aws dynamodb update-continuous-backups \
    --table-name "$TF_LOCK_TABLE" \
    --region "$TF_STATE_REGION" \
    --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true

  local table_arn
  table_arn="$(aws dynamodb describe-table \
    --table-name "$TF_LOCK_TABLE" \
    --region "$TF_STATE_REGION" \
    --query 'Table.TableArn' \
    --output text)"
  aws dynamodb tag-resource \
    --resource-arn "$table_arn" \
    --region "$TF_STATE_REGION" \
    --tags \
      Key=Project,Value=SiriusDemo \
      Key=Environment,Value=demo \
      Key=ManagedBy,Value=bootstrap \
      Key=Purpose,Value=TerraformState \
      Key=Protected,Value=true
}

check_backend() {
  local buckets tables
  buckets="$(bucket_status)"
  if table_exists; then
    tables="present"
  else
    local rc=$?
    if [ "$rc" -eq 2 ]; then
      return 1
    fi
    tables="missing"
  fi
  printf 'bucket=%s\ntable=%s\n' "$buckets" "$tables"
}

ensure_backend() {
  echo "Terraform backend: s3://${TF_STATE_BUCKET}/${TF_STATE_KEY} (${TF_STATE_REGION}), lock ${TF_LOCK_TABLE}"
  create_bucket_if_missing
  enforce_bucket_settings
  ensure_lock_table
  echo "Terraform backend is ready."
}

command="${1:-ensure}"
case "$command" in
  ensure)
    ensure_backend
    ;;
  check)
    check_backend
    ;;
  *)
    echo "Usage: $0 [ensure|check]" >&2
    exit 2
    ;;
esac
