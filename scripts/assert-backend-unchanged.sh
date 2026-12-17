#!/bin/bash
# Fail when cleanup removed a Terraform backend resource that existed beforehand.
# Usage: ./scripts/assert-backend-unchanged.sh backend-before.txt

set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  echo "Usage: $0 <backend-before.txt>" >&2
  exit 2
fi

BEFORE_FILE="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AFTER_FILE="$(mktemp)"
trap 'rm -f "$AFTER_FILE"' EXIT

"$SCRIPT_DIR/ensure-terraform-backend.sh" check >"$AFTER_FILE"

value_of() {
  local file="$1"
  local key="$2"
  awk -F= -v key="$key" '$1 == key { print $2; exit }' "$file"
}

fail=0
for key in bucket table; do
  before="$(value_of "$BEFORE_FILE" "$key")"
  after="$(value_of "$AFTER_FILE" "$key")"
  echo "Terraform backend ${key}: before=${before:-unknown} after=${after:-unknown}"
  if [ "$before" = "present" ] && [ "$after" != "present" ]; then
    echo "Cleanup removed the Terraform ${key}. This workflow must not delete remote state." >&2
    fail=1
  fi
done

exit "$fail"
