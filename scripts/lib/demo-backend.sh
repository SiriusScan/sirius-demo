#!/bin/bash
# Shared helpers for the SiriusScan demo Terraform backend.
# Source this file; executing it prints the parsed backend and exits.

# Resolve the repository root without changing the caller's working directory.
demo_repo_root() {
  if [ -n "${DEMO_REPO_ROOT:-}" ]; then
    (cd "$DEMO_REPO_ROOT" && pwd)
    return
  fi
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # This file lives in scripts/lib.
  (cd "$here/../.." && pwd)
}

demo_backend_file() {
  echo "$(demo_repo_root)/infra/demo/main.tf"
}

# Read one assignment from the s3 backend block in infra/demo/main.tf.
# The backend block is the single source of truth for the bucket, key,
# region, and lock table. Shell scripts must not hard-code a second copy.
parse_backend_value() {
  local key="$1"
  local file="$2"
  awk -v key="$key" '
    /backend[[:space:]]+"s3"/ { in_backend = 1; next }
    in_backend && /^[[:space:]]*}/ { exit }
    in_backend && $1 == key {
      value = $3
      gsub(/"/, "", value)
      print value
      exit
    }
  ' "$file"
}

load_backend_config() {
  local file
  file="$(demo_backend_file)"
  if [ ! -f "$file" ]; then
    echo "Terraform backend file not found: $file" >&2
    return 1
  fi
  TF_STATE_BUCKET="$(parse_backend_value bucket "$file")"
  TF_STATE_KEY="$(parse_backend_value key "$file")"
  TF_STATE_REGION="$(parse_backend_value region "$file")"
  TF_LOCK_TABLE="$(parse_backend_value dynamodb_table "$file")"
  if [ -z "$TF_STATE_BUCKET" ] || [ -z "$TF_STATE_KEY" ] || [ -z "$TF_STATE_REGION" ] || [ -z "$TF_LOCK_TABLE" ]; then
    echo "Failed to parse the s3 backend block in $file" >&2
    return 1
  fi
}

# True when a cleanup or sweep must not delete this resource.
# kind is "bucket" or "table".
backend_is_protected() {
  local kind="$1"
  local name="$2"
  local bucket="" table=""
  bucket="$(parse_backend_value bucket "$(demo_backend_file)" 2>/dev/null || true)"
  table="$(parse_backend_value dynamodb_table "$(demo_backend_file)" 2>/dev/null || true)"

  case "$kind" in
    bucket | s3)
      if [ -n "$bucket" ] && [ "$name" = "$bucket" ]; then
        return 0
      fi
      # Any state bucket using the demo naming convention is protected,
      # even if main.tf and a caller disagree.
      [[ "$name" == sirius-demo-tfstate-* ]]
      ;;
    table | dynamodb)
      if [ -n "$table" ] && [ "$name" = "$table" ]; then
        return 0
      fi
      [ "$name" = "sirius-demo-tflock" ]
      ;;
    *)
      return 1
      ;;
  esac
}

# Exit the caller if something is about to delete the Terraform backend.
# The kind argument is informational; the name is checked against both the
# state bucket and the lock table so a mismatched kind cannot slip through.
assert_safe_to_delete() {
  local kind="$1"
  local name="$2"
  if backend_is_protected bucket "$name" || backend_is_protected table "$name"; then
    echo "Refusing to delete Terraform backend ${kind}: ${name}" >&2
    exit 1
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  load_backend_config
  printf 'bucket=%s\nkey=%s\nregion=%s\ntable=%s\n' \
    "$TF_STATE_BUCKET" "$TF_STATE_KEY" "$TF_STATE_REGION" "$TF_LOCK_TABLE"
fi
