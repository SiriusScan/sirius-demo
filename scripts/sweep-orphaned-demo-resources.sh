#!/bin/bash
# Remove demo EC2 instances, Elastic IPs, security groups, and IAM roles that
# are not the resources Terraform just applied.
#
# The remote state bucket and lock table are never candidates. The managed
# instance and the Elastic IP serving its public address are never deleted.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/demo-backend.sh
source "$SCRIPT_DIR/lib/demo-backend.sh"

ROOT="$(demo_repo_root)"
cd "$ROOT"

TERRAFORM_DIR="${TERRAFORM_DIR:-infra/demo}"
AWS_REGION="${AWS_REGION:-us-west-2}"
SELECT="$ROOT/scripts/lib/select_demo_resources.py"
DRY_RUN="${SWEEP_DRY_RUN:-}"

load_backend_config
if ! backend_is_protected bucket "$TF_STATE_BUCKET" || ! backend_is_protected table "$TF_LOCK_TABLE"; then
  echo "Terraform backend is not protected; refusing to sweep" >&2
  exit 1
fi
echo "Sweep will not touch s3://${TF_STATE_BUCKET} or DynamoDB table ${TF_LOCK_TABLE}"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

managed_instance="$(terraform -chdir="$TERRAFORM_DIR" output -raw instance_id)"
managed_eip="$(terraform -chdir="$TERRAFORM_DIR" output -raw elastic_ip)"
managed_sg="$(terraform -chdir="$TERRAFORM_DIR" output -raw security_group_id)"

if [ -z "$managed_instance" ] || [ "$managed_instance" = "None" ]; then
  echo "Terraform did not report a managed instance id; refusing to sweep" >&2
  exit 1
fi

managed_alloc=""
if [ -n "$managed_eip" ] && [ "$managed_eip" != "None" ]; then
  managed_alloc="$(aws ec2 describe-addresses \
    --region "$AWS_REGION" \
    --public-ips "$managed_eip" \
    --query 'Addresses[0].AllocationId' \
    --output text 2>/dev/null || true)"
  if [ "$managed_alloc" = "None" ] || [ "$managed_alloc" = "null" ]; then
    managed_alloc=""
  fi
fi

profile_arn="$(aws ec2 describe-instances \
  --region "$AWS_REGION" \
  --instance-ids "$managed_instance" \
  --query 'Reservations[0].Instances[0].IamInstanceProfile.Arn' \
  --output text 2>/dev/null || true)"
managed_profile="${profile_arn##*/}"
if [ "$managed_profile" = "None" ] || [ "$managed_profile" = "null" ]; then
  managed_profile=""
fi

managed_role=""
if [ -n "$managed_profile" ]; then
  managed_role="$(aws iam get-instance-profile \
    --instance-profile-name "$managed_profile" \
    --query 'InstanceProfile.Roles[0].RoleName' \
    --output text 2>/dev/null || true)"
  if [ "$managed_role" = "None" ] || [ "$managed_role" = "null" ]; then
    managed_role=""
  fi
fi

aws ec2 describe-instances \
  --region "$AWS_REGION" \
  --filters \
    "Name=tag:Project,Values=SiriusDemo" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --output json >"$tmp_dir/instances.json"

aws ec2 describe-addresses \
  --region "$AWS_REGION" \
  --filters "Name=tag:Project,Values=SiriusDemo" \
  --output json >"$tmp_dir/addresses.json"

aws ec2 describe-security-groups \
  --region "$AWS_REGION" \
  --filters "Name=group-name,Values=sirius-demo-sg*" \
  --output json >"$tmp_dir/groups.json"

profiles_text="$(aws iam list-instance-profiles \
  --query "InstanceProfiles[?contains(InstanceProfileName, 'sirius-demo-instance-profile')].InstanceProfileName" \
  --output text 2>/dev/null || true)"
roles_text="$(aws iam list-roles \
  --query "Roles[?contains(RoleName, 'sirius-demo-instance-role')].RoleName" \
  --output text 2>/dev/null || true)"

SWEEP_PROFILES="$profiles_text" \
SWEEP_ROLES="$roles_text" \
SWEEP_INSTANCE="$managed_instance" \
SWEEP_ALLOC="$managed_alloc" \
SWEEP_IP="$managed_eip" \
SWEEP_SG="$managed_sg" \
SWEEP_PROFILE="$managed_profile" \
SWEEP_ROLE="$managed_role" \
  python3 - "$SELECT" "$tmp_dir/instances.json" "$tmp_dir/addresses.json" "$tmp_dir/groups.json" \
  >"$tmp_dir/plan.json" <<'PY'
import json, os, subprocess, sys
select, instances_path, addresses_path, groups_path = sys.argv[1:]

def call(command, payload):
    proc = subprocess.run(
        [sys.executable, select, command],
        input=json.dumps(payload).encode(),
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(proc.stdout.decode())

instances = call("normalize-instances", json.load(open(instances_path)))["instances"]
addresses = call("normalize-addresses", json.load(open(addresses_path)))["addresses"]
groups = []
raw_groups = json.load(open(groups_path)).get("SecurityGroups") or []
for group in raw_groups:
    groups.append({
        "Id": group.get("GroupId") or "",
        "Name": group.get("GroupName") or "",
        "Attached": False,
    })
for instance in instances:
    for group_id in instance.get("SecurityGroupIds") or []:
        for group in groups:
            if group["Id"] == group_id:
                group["Attached"] = True

def split_names(raw):
    if not raw or raw.strip() in {"None", "null"}:
        return []
    return raw.split()

profile_name = os.environ.get("SWEEP_PROFILE", "")
role_name = os.environ.get("SWEEP_ROLE", "")
profiles = []
for name in split_names(os.environ.get("SWEEP_PROFILES", "")):
    attached = False
    for instance in instances:
        if (instance.get("ProfileArn") or "").endswith("/" + name):
            attached = True
    profiles.append({"Name": name, "Attached": attached})
roles = [{"Name": name, "Attached": name == role_name} for name in split_names(os.environ.get("SWEEP_ROLES", ""))]

plan = call("plan-sweep", {
    "instances": instances,
    "addresses": addresses,
    "security_groups": groups,
    "profiles": profiles,
    "roles": roles,
    "managed": {
        "instance_id": os.environ.get("SWEEP_INSTANCE", ""),
        "eip_allocation_id": os.environ.get("SWEEP_ALLOC", ""),
        "public_ip": os.environ.get("SWEEP_IP", ""),
        "security_group_id": os.environ.get("SWEEP_SG", ""),
        "instance_profile": profile_name,
        "role_name": role_name,
    },
})
json.dump(plan, sys.stdout)
if not plan.get("ok", False):
    raise SystemExit(1)
PY

run_or_dry() {
  if [ -n "$DRY_RUN" ]; then
    echo "dry-run: $*"
    return 0
  fi
  "$@"
}

refuse_managed() {
  local kind="$1"
  local value="$2"
  local managed="$3"
  assert_safe_to_delete "$kind" "$value"
  if [ -n "$managed" ] && [ "$value" = "$managed" ]; then
    echo "Refusing to delete managed ${kind} ${value}" >&2
    exit 1
  fi
}

python3 - "$tmp_dir/plan.json" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
print("Orphan sweep plan:")
print("  terminate instances:", " ".join(plan.get("terminate") or []) or "(none)")
print("  release eips:", " ".join(item["AllocationId"] for item in plan.get("release") or []) or "(none)")
print("  delete security groups:", " ".join(plan.get("delete_security_groups") or []) or "(none)")
print("  delete instance profiles:", " ".join(plan.get("delete_profiles") or []) or "(none)")
print("  delete roles:", " ".join(plan.get("delete_roles") or []) or "(none)")
PY

while IFS= read -r allocation_id; do
  [ -n "$allocation_id" ] || continue
  refuse_managed eip "$allocation_id" "$managed_alloc"
  association_id="$(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
matches=[item for item in plan.get("release") or [] if item["AllocationId"]==sys.argv[2]];
print(matches[0].get("AssociationId") or "" if matches else "")' "$tmp_dir/plan.json" "$allocation_id")"
  if [ -n "$association_id" ]; then
    echo "Disassociating ${association_id} before releasing ${allocation_id}"
    run_or_dry aws ec2 disassociate-address --region "$AWS_REGION" --association-id "$association_id"
  fi
  echo "Releasing orphan Elastic IP ${allocation_id}"
  run_or_dry aws ec2 release-address --region "$AWS_REGION" --allocation-id "$allocation_id"
done < <(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
[print(item["AllocationId"]) for item in plan.get("release") or []]' "$tmp_dir/plan.json")

while IFS= read -r instance_id; do
  [ -n "$instance_id" ] || continue
  refuse_managed instance "$instance_id" "$managed_instance"
  echo "Terminating orphan demo instance ${instance_id}"
  run_or_dry aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$instance_id"
done < <(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
[print(item) for item in plan.get("terminate") or []]' "$tmp_dir/plan.json")

delete_with_retry() {
  local description="$1"
  shift
  local try
  for try in 1 2 3 4 5 6; do
    if run_or_dry "$@"; then
      return 0
    fi
    echo "Waiting to ${description} (attempt ${try})"
    sleep 5
  done
  echo "warning: could not ${description}; leaving it for the next cleanup run" >&2
  return 0
}

while IFS= read -r group_id; do
  [ -n "$group_id" ] || continue
  refuse_managed security-group "$group_id" "$managed_sg"
  echo "Deleting orphan security group ${group_id}"
  delete_with_retry "delete security group ${group_id}" \
    aws ec2 delete-security-group --region "$AWS_REGION" --group-id "$group_id"
done < <(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
[print(item) for item in plan.get("delete_security_groups") or []]' "$tmp_dir/plan.json")

while IFS= read -r profile_name; do
  [ -n "$profile_name" ] || continue
  refuse_managed instance-profile "$profile_name" "$managed_profile"
  role_in_profile="$(aws iam get-instance-profile \
    --instance-profile-name "$profile_name" \
    --query 'InstanceProfile.Roles[0].RoleName' \
    --output text 2>/dev/null || true)"
  if [ -n "$role_in_profile" ] && [ "$role_in_profile" != "None" ]; then
    echo "Removing ${role_in_profile} from instance profile ${profile_name}"
    run_or_dry aws iam remove-role-from-instance-profile \
      --instance-profile-name "$profile_name" \
      --role-name "$role_in_profile" || true
  fi
  echo "Deleting orphan instance profile ${profile_name}"
  delete_with_retry "delete instance profile ${profile_name}" \
    aws iam delete-instance-profile --instance-profile-name "$profile_name"
done < <(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
[print(item) for item in plan.get("delete_profiles") or []]' "$tmp_dir/plan.json")

while IFS= read -r role_name; do
  [ -n "$role_name" ] || continue
  refuse_managed role "$role_name" "$managed_role"
  still_used="$(aws iam list-instance-profiles-for-role \
    --role-name "$role_name" \
    --query 'InstanceProfiles[].InstanceProfileName' \
    --output text 2>/dev/null || true)"
  if [ -n "$still_used" ] && [ "$still_used" != "None" ]; then
    echo "Skipping role ${role_name}; still used by profile ${still_used}"
    continue
  fi
  attached="$(aws iam list-attached-role-policies \
    --role-name "$role_name" \
    --query 'AttachedPolicies[].PolicyArn' \
    --output text 2>/dev/null || true)"
  for policy_arn in $attached; do
    if [ -z "$policy_arn" ] || [ "$policy_arn" = "None" ]; then
      continue
    fi
    echo "Detaching ${policy_arn} from ${role_name}"
    run_or_dry aws iam detach-role-policy --role-name "$role_name" --policy-arn "$policy_arn" || true
  done
  inline="$(aws iam list-role-policies \
    --role-name "$role_name" \
    --query 'PolicyNames[]' \
    --output text 2>/dev/null || true)"
  for policy_name in $inline; do
    if [ -z "$policy_name" ] || [ "$policy_name" = "None" ]; then
      continue
    fi
    echo "Deleting inline policy ${policy_name} from ${role_name}"
    run_or_dry aws iam delete-role-policy --role-name "$role_name" --policy-name "$policy_name" || true
  done
  echo "Deleting orphan IAM role ${role_name}"
  delete_with_retry "delete IAM role ${role_name}" \
    aws iam delete-role --role-name "$role_name"
done < <(python3 -c 'import json,sys; plan=json.load(open(sys.argv[1]));
[print(item) for item in plan.get("delete_roles") or []]' "$tmp_dir/plan.json")

echo "Orphan sweep finished."
