#!/bin/bash
# Import already-running SiriusScan demo resources into Terraform state.
#
# Run after `terraform init` and before `terraform apply` when the state
# bucket is empty but the live EC2 instance, Elastic IP, security group,
# IAM role, or key pair is still in AWS. Resources already recorded in
# state are skipped. If several instances or Elastic IPs exist and DNS
# does not identify one, this script stops without importing anything.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/demo-backend.sh
source "$SCRIPT_DIR/lib/demo-backend.sh"

ROOT="$(demo_repo_root)"
cd "$ROOT"

TERRAFORM_DIR="${TERRAFORM_DIR:-infra/demo}"
AWS_REGION="${AWS_REGION:-us-west-2}"
DEMO_DOMAIN="${DEMO_DOMAIN:-scan.opensecurity.com}"
DEMO_BASE_DOMAIN="${DEMO_BASE_DOMAIN:-opensecurity.com}"
SELECT="$ROOT/scripts/lib/select_demo_resources.py"

: "${TF_VAR_vpc_id:?TF_VAR_vpc_id is required so terraform import can load the configuration}"
: "${TF_VAR_subnet_id:?TF_VAR_subnet_id is required so terraform import can load the configuration}"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

aws_text() {
  local value="$1"
  if [ -z "$value" ] || [ "$value" = "None" ] || [ "$value" = "null" ]; then
    printf ''
  else
    printf '%s' "$value"
  fi
}

echo "Looking for an existing demo environment to adopt into Terraform state"

dns_ip=""
zone_id="$(aws_text "$(aws route53 list-hosted-zones-by-name \
  --dns-name "${DEMO_BASE_DOMAIN}." \
  --max-items 1 \
  --query "HostedZones[?Name=='${DEMO_BASE_DOMAIN}.'].Id | [0]" \
  --output text 2>/dev/null || true)")"
zone_id="${zone_id#/hostedzone/}"
if [ -n "$zone_id" ]; then
  dns_ip="$(aws_text "$(aws route53 list-resource-record-sets \
    --hosted-zone-id "$zone_id" \
    --query "ResourceRecordSets[?Name=='${DEMO_DOMAIN}.' && Type=='A'].ResourceRecords[0].Value | [0]" \
    --output text 2>/dev/null || true)")"
  echo "Route 53 A record for ${DEMO_DOMAIN}: ${dns_ip:-<none>}"
else
  echo "No Route 53 hosted zone for ${DEMO_BASE_DOMAIN}; continuing without a DNS match"
fi

describe_demo_instances() {
  local filter_name="$1"
  local filter_value="$2"
  aws ec2 describe-instances \
    --region "$AWS_REGION" \
    --filters \
      "Name=${filter_name},Values=${filter_value}" \
      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --output json
}

describe_demo_instances "tag:Project" "SiriusDemo" >"$tmp_dir/by-project.json"
describe_demo_instances "tag:Name" "sirius-demo" >"$tmp_dir/by-name.json"

python3 - "$SELECT" "$tmp_dir/by-project.json" "$tmp_dir/by-name.json" >"$tmp_dir/instances.json" <<'PY'
import json, subprocess, sys
select, project_path, name_path = sys.argv[1:]

def normalize(path):
    proc = subprocess.run(
        [sys.executable, select, "normalize-instances"],
        input=open(path, "rb").read(),
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(proc.stdout.decode())["instances"]

merged = {}
for item in normalize(project_path) + normalize(name_path):
    merged[item["Id"]] = item
json.dump({"instances": list(merged.values())}, sys.stdout)
PY

aws ec2 describe-addresses \
  --region "$AWS_REGION" \
  --filters "Name=tag:Project,Values=SiriusDemo" \
  --output json >"$tmp_dir/addresses-tagged.json"

if [ -n "$dns_ip" ]; then
  aws ec2 describe-addresses \
    --region "$AWS_REGION" \
    --public-ips "$dns_ip" \
    --output json >"$tmp_dir/addresses-dns.json" 2>/dev/null || echo '{"Addresses":[]}' >"$tmp_dir/addresses-dns.json"
else
  echo '{"Addresses":[]}' >"$tmp_dir/addresses-dns.json"
fi

# Pull the address attached to each candidate so an untagged EIP is still adopted.
echo '{"Addresses":[]}' >"$tmp_dir/addresses-attached.json"
python3 - "$tmp_dir/instances.json" "$tmp_dir/addresses-attached.json" <<'PY'
import json, os, subprocess, sys
instances = json.load(open(sys.argv[1]))["instances"]
region = os.environ.get("AWS_REGION", "us-west-2")
merged = []
for instance in instances:
    proc = subprocess.run(
        [
            "aws", "ec2", "describe-addresses",
            "--region", region,
            "--filters", f"Name=instance-id,Values={instance['Id']}",
            "--output", "json",
        ],
        stdout=subprocess.PIPE,
        check=True,
    )
    payload = json.loads(proc.stdout.decode() or '{"Addresses":[]}')
    merged.extend(payload.get("Addresses") or [])
json.dump({"Addresses": merged}, open(sys.argv[2], "w"))
PY

python3 - "$SELECT" \
  "$tmp_dir/addresses-tagged.json" \
  "$tmp_dir/addresses-dns.json" \
  "$tmp_dir/addresses-attached.json" \
  >"$tmp_dir/addresses.json" <<'PY'
import json, subprocess, sys
select, tagged, dns, attached = sys.argv[1:]

def normalize(path):
    proc = subprocess.run(
        [sys.executable, select, "normalize-addresses"],
        input=open(path, "rb").read(),
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(proc.stdout.decode())["addresses"]

merged = {}
for item in normalize(tagged) + normalize(dns) + normalize(attached):
    merged[item["AllocationId"]] = item
json.dump({"addresses": list(merged.values())}, sys.stdout)
PY

key_exists=false
if aws ec2 describe-key-pairs \
  --region "$AWS_REGION" \
  --key-names sirius-demo-key \
  --query 'KeyPairs[0].KeyName' \
  --output text >/dev/null 2>&1; then
  key_exists=true
  echo "Found key pair sirius-demo-key"
fi

import_key=false
if [ -n "${TF_VAR_public_key//[[:space:]]/}" ]; then
  import_key=true
fi

# First pass selects the instance so IAM is fetched only for that role.
ADOPT_DNS_IP="$dns_ip" \
ADOPT_IMPORT_KEY="$import_key" \
ADOPT_KEY_EXISTS="$key_exists" \
ADOPT_ROLE_NAME="" \
ADOPT_INLINE="[]" \
ADOPT_ATTACHED="[]" \
ADOPT_STATE="[]" \
DEMO_INSTANCE_ID="${DEMO_INSTANCE_ID:-}" \
DEMO_EIP_ALLOCATION_ID="${DEMO_EIP_ALLOCATION_ID:-}" \
  python3 - "$SELECT" "$tmp_dir/instances.json" "$tmp_dir/addresses.json" \
  >"$tmp_dir/preview.json" <<'PY'
import json, os, subprocess, sys
select, instances_path, addresses_path = sys.argv[1:]
payload = {
    "instances": json.load(open(instances_path))["instances"],
    "addresses": json.load(open(addresses_path))["addresses"],
    "dns_ip": os.environ.get("ADOPT_DNS_IP", ""),
    "override_instance_id": os.environ.get("DEMO_INSTANCE_ID", ""),
    "override_eip_allocation_id": os.environ.get("DEMO_EIP_ALLOCATION_ID", ""),
    "import_key": os.environ.get("ADOPT_IMPORT_KEY") == "true",
    "key_exists": os.environ.get("ADOPT_KEY_EXISTS") == "true",
    "role_name": "",
    "inline_policies": [],
    "attached_policy_arns": [],
    "state_addresses": [],
}
proc = subprocess.run(
    [sys.executable, select, "plan-imports"],
    input=json.dumps(payload).encode(),
    stdout=subprocess.PIPE,
)
sys.stdout.buffer.write(proc.stdout)
if proc.returncode != 0:
    sys.stderr.write(proc.stdout.decode())
    raise SystemExit(proc.returncode)
PY

chosen_instance="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("instance_id") or "")' "$tmp_dir/preview.json")"
role_name=""
inline_policies="[]"
attached_policies="[]"
if [ -n "$chosen_instance" ]; then
  echo "Adopting demo instance ${chosen_instance}"
  profile_arn="$(aws_text "$(aws ec2 describe-instances \
    --region "$AWS_REGION" \
    --instance-ids "$chosen_instance" \
    --query 'Reservations[0].Instances[0].IamInstanceProfile.Arn' \
    --output text)")"
  profile_name="${profile_arn##*/}"
  if [ -n "$profile_name" ]; then
    role_name="$(aws_text "$(aws iam get-instance-profile \
      --instance-profile-name "$profile_name" \
      --query 'InstanceProfile.Roles[0].RoleName' \
      --output text)")"
  fi
  if [ -n "$role_name" ]; then
    attached_policies="$(aws iam list-attached-role-policies \
      --role-name "$role_name" \
      --query 'AttachedPolicies[].PolicyArn' \
      --output json)"
    inline_policies="$(aws iam list-role-policies \
      --role-name "$role_name" \
      --query 'PolicyNames' \
      --output json)"
  fi
else
  echo "No existing demo instance to adopt; Terraform will create one if the configuration requires it"
fi

state_addresses="$(terraform -chdir="$TERRAFORM_DIR" state list 2>/dev/null || true)"
state_json="$(python3 -c 'import json,sys; print(json.dumps([line for line in sys.stdin.read().splitlines() if line.strip()]))' <<<"$state_addresses")"

ADOPT_DNS_IP="$dns_ip" \
ADOPT_IMPORT_KEY="$import_key" \
ADOPT_KEY_EXISTS="$key_exists" \
ADOPT_ROLE_NAME="$role_name" \
ADOPT_INLINE="$inline_policies" \
ADOPT_ATTACHED="$attached_policies" \
ADOPT_STATE="$state_json" \
DEMO_INSTANCE_ID="${DEMO_INSTANCE_ID:-}" \
DEMO_EIP_ALLOCATION_ID="${DEMO_EIP_ALLOCATION_ID:-}" \
  python3 - "$SELECT" "$tmp_dir/instances.json" "$tmp_dir/addresses.json" \
  >"$tmp_dir/plan.json" <<'PY'
import json, os, subprocess, sys
select, instances_path, addresses_path = sys.argv[1:]
payload = {
    "instances": json.load(open(instances_path))["instances"],
    "addresses": json.load(open(addresses_path))["addresses"],
    "dns_ip": os.environ.get("ADOPT_DNS_IP", ""),
    "override_instance_id": os.environ.get("DEMO_INSTANCE_ID", ""),
    "override_eip_allocation_id": os.environ.get("DEMO_EIP_ALLOCATION_ID", ""),
    "import_key": os.environ.get("ADOPT_IMPORT_KEY") == "true",
    "key_exists": os.environ.get("ADOPT_KEY_EXISTS") == "true",
    "role_name": os.environ.get("ADOPT_ROLE_NAME", ""),
    "inline_policies": json.loads(os.environ.get("ADOPT_INLINE") or "[]"),
    "attached_policy_arns": json.loads(os.environ.get("ADOPT_ATTACHED") or "[]"),
    "state_addresses": json.loads(os.environ.get("ADOPT_STATE") or "[]"),
}
proc = subprocess.run(
    [sys.executable, select, "plan-imports"],
    input=json.dumps(payload).encode(),
    stdout=subprocess.PIPE,
)
sys.stdout.buffer.write(proc.stdout)
if proc.returncode != 0:
    sys.stderr.write(proc.stdout.decode())
    raise SystemExit(proc.returncode)
PY

python3 - "$tmp_dir/plan.json" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
for warning in plan.get("warnings") or []:
    print(f"warning: {warning}")
imports = plan.get("imports") or []
if not imports:
    print("No existing demo resources need to be imported.")
else:
    print(f"Importing {len(imports)} existing resource(s) into Terraform state:")
    for item in imports:
        print(f"  {item['address']} <= {item['id']}")
PY

python3 - "$tmp_dir/plan.json" <<'PY' >"$tmp_dir/imports.tsv"
import json, sys
plan = json.load(open(sys.argv[1]))
for item in plan.get("imports") or []:
    sys.stdout.write(f"{item['address']}\t{item['id']}\n")
PY

while IFS="$(printf '\t')" read -r address import_id; do
  [ -n "$address" ] || continue
  if terraform -chdir="$TERRAFORM_DIR" state list | grep -Fxq "$address"; then
    echo "State already contains ${address}"
    continue
  fi
  echo "terraform import ${address} ${import_id}"
  terraform -chdir="$TERRAFORM_DIR" import -input=false -lock-timeout=5m "$address" "$import_id"
done <"$tmp_dir/imports.tsv"

running_ids="$(aws ec2 describe-instances \
  --region "$AWS_REGION" \
  --filters \
    "Name=tag:Project,Values=SiriusDemo" \
    "Name=instance-state-name,Values=pending,running" \
  --query 'Reservations[].Instances[].InstanceId' \
  --output text)"
running_ids="$(echo "$running_ids" | tr '\t' ' ')"
if [ -n "${running_ids// /}" ]; then
  if ! terraform -chdir="$TERRAFORM_DIR" state list | grep -Fxq 'aws_instance.demo'; then
    echo "Running demo instances (${running_ids}) are not in Terraform state." >&2
    echo "Refusing to continue because apply would create a second instance." >&2
    exit 1
  fi
fi

echo "Adoption finished."
