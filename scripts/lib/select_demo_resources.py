#!/usr/bin/env python3
"""Decide which existing SiriusScan demo resources to adopt or sweep.

The shell scripts gather AWS responses and apply this module's decisions.
Keeping the decisions here lets tests cover ambiguous DNS, duplicate
instances, and the Elastic IP without calling AWS.
"""

from __future__ import annotations

import json
import sys
from typing import Any

SSM_POLICY_ARN = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
CLOUDWATCH_POLICY_ARN = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
INLINE_POLICY_PREFIX = "sirius-demo-ssm-parameters"
SECURITY_GROUP_PREFIX = "sirius-demo-sg"
KEY_PAIR_NAME = "sirius-demo-key"
ACTIVE_STATES = ("pending", "running")
SWEEP_INSTANCE_STATES = ("pending", "running", "stopping", "stopped")


def _blank(value: Any) -> bool:
    return value is None or str(value).strip() == ""


def instances_from_describe(payload: dict) -> list[dict]:
    """Normalize an ec2.DescribeInstances response."""
    found = []
    for reservation in payload.get("Reservations") or []:
        for inst in reservation.get("Instances") or []:
            tags = {tag.get("Key"): tag.get("Value") for tag in inst.get("Tags") or []}
            groups = inst.get("SecurityGroups") or []
            profile = inst.get("IamInstanceProfile") or {}
            state = (inst.get("State") or {}).get("Name") or ""
            found.append(
                {
                    "Id": inst.get("InstanceId") or "",
                    "State": state,
                    "Launch": inst.get("LaunchTime") or "",
                    "Ip": inst.get("PublicIpAddress") or "",
                    "KeyName": inst.get("KeyName") or "",
                    "ProfileArn": profile.get("Arn") or "",
                    "SecurityGroupIds": [group.get("GroupId") or "" for group in groups],
                    "SecurityGroupNames": [group.get("GroupName") or "" for group in groups],
                    "Tags": tags,
                }
            )
    return [item for item in found if item["Id"]]


def addresses_from_describe(payload: dict) -> list[dict]:
    """Normalize an ec2.DescribeAddresses response."""
    found = []
    for address in payload.get("Addresses") or []:
        found.append(
            {
                "AllocationId": address.get("AllocationId") or "",
                "AssociationId": address.get("AssociationId") or "",
                "PublicIp": address.get("PublicIp") or "",
                "InstanceId": address.get("InstanceId") or "",
            }
        )
    return [item for item in found if item["AllocationId"]]


def _instance_ips(instance: dict, addresses: list[dict]) -> set[str]:
    ips = set()
    if instance.get("Ip"):
        ips.add(instance["Ip"])
    for address in addresses:
        if address.get("InstanceId") == instance.get("Id") and address.get("PublicIp"):
            ips.add(address["PublicIp"])
    return ips


def select_instance(
    instances: list[dict],
    addresses: list[dict] | None = None,
    dns_ip: str | None = None,
    override_id: str | None = None,
) -> tuple[dict | None, str | None]:
    """Pick the live demo instance to adopt.

    Prefer an explicit id, then the instance whose public IP or associated
    Elastic IP matches the Route 53 A record. If several instances remain and
    none match DNS, fail instead of guessing.
    """
    addresses = addresses or []
    instances = [item for item in instances if item.get("Id")]
    if override_id:
        matches = [item for item in instances if item["Id"] == override_id]
        if not matches:
            return None, f"DEMO_INSTANCE_ID {override_id} was not found among demo instances"
        return matches[0], None

    active = [item for item in instances if item.get("State") in ACTIVE_STATES]

    # DNS wins over "the only running instance". The A record is what
    # scan.opensecurity.com is actually serving, including when that
    # address is still attached to a stopped instance.
    if dns_ip:
        matched = [item for item in instances if dns_ip in _instance_ips(item, addresses)]
        if len(matched) == 1:
            return matched[0], None
        if len(matched) > 1:
            listed = ", ".join(item["Id"] for item in matched)
            return None, f"multiple demo instances use DNS address {dns_ip}: {listed}"

    if len(active) == 1:
        return active[0], None
    if len(instances) == 1:
        return instances[0], None
    if not instances:
        return None, None

    listed = ", ".join(
        f"{item['Id']} ({item.get('Ip') or 'no-ip'}, {item.get('State')})" for item in instances
    )
    return (
        None,
        "multiple demo instances and none match the DNS A record for "
        f"scan.opensecurity.com: {listed}. Re-run the workflow with instance_id set.",
    )


def select_eip(
    addresses: list[dict],
    dns_ip: str | None = None,
    instance_id: str | None = None,
    override_alloc: str | None = None,
) -> tuple[dict | None, str | None]:
    """Pick the Elastic IP to adopt so apply does not allocate a second one."""
    addresses = [item for item in addresses if item.get("AllocationId")]
    if override_alloc:
        matches = [item for item in addresses if item["AllocationId"] == override_alloc]
        if not matches:
            return None, f"DEMO_EIP_ALLOCATION_ID {override_alloc} was not found"
        return matches[0], None

    # Prefer the address DNS already publishes. Adopting a different EIP
    # would move scan.opensecurity.com off the address that is live today.
    if dns_ip:
        matched = [item for item in addresses if item.get("PublicIp") == dns_ip]
        if len(matched) == 1:
            return matched[0], None
        if len(matched) > 1:
            listed = ", ".join(item["AllocationId"] for item in matched)
            return None, f"multiple Elastic IPs match DNS address {dns_ip}: {listed}"

    if instance_id:
        attached = [item for item in addresses if item.get("InstanceId") == instance_id]
        if len(attached) == 1:
            return attached[0], None
        if len(attached) > 1:
            listed = ", ".join(item["AllocationId"] for item in attached)
            return None, f"instance {instance_id} has multiple Elastic IPs: {listed}"

    if len(addresses) == 1:
        return addresses[0], None
    if not addresses:
        return None, None

    listed = ", ".join(
        f"{item['AllocationId']} ({item.get('PublicIp') or 'no-ip'})" for item in addresses
    )
    return (
        None,
        "multiple demo Elastic IPs and none match the instance or DNS: "
        f"{listed}. Re-run the workflow with eip_allocation_id set.",
    )


def select_security_group(instance: dict | None) -> tuple[dict | None, str | None]:
    """Choose the demo security group attached to the adopted instance."""
    if not instance:
        return None, None
    pairs = list(
        zip(
            instance.get("SecurityGroupIds") or [],
            instance.get("SecurityGroupNames") or [],
        )
    )
    demo_groups = [
        {"Id": group_id, "Name": name}
        for group_id, name in pairs
        if group_id and name.startswith(SECURITY_GROUP_PREFIX)
    ]
    if len(demo_groups) == 1:
        return demo_groups[0], None
    if len(demo_groups) > 1:
        listed = ", ".join(group["Id"] for group in demo_groups)
        return None, f"instance has multiple sirius-demo security groups: {listed}"
    return None, None


def select_inline_policy(policy_names: list[str]) -> tuple[str | None, str | None]:
    matches = [name for name in policy_names if name.startswith(INLINE_POLICY_PREFIX)]
    if len(matches) == 1:
        return matches[0], None
    if len(matches) > 1:
        return None, f"multiple inline SSM policies on the demo role: {', '.join(matches)}"
    return None, None


def profile_name_from_arn(profile_arn: str) -> str:
    if _blank(profile_arn) or "/" not in profile_arn:
        return ""
    return profile_arn.rsplit("/", 1)[-1]


def _already(state_addresses: set[str], address: str) -> bool:
    return address in state_addresses


def plan_imports(spec: dict) -> dict:
    """Build the terraform import list for a recovered demo environment.

    spec keys:
      instances, addresses: normalized lists
      dns_ip, override_instance_id, override_eip_allocation_id
      import_key: bool
      key_exists: bool
      role_name, inline_policies, attached_policy_arns
      state_addresses: list of addresses already in state
    """
    state_addresses = set(spec.get("state_addresses") or [])
    instance, instance_error = select_instance(
        spec.get("instances") or [],
        spec.get("addresses") or [],
        spec.get("dns_ip") or None,
        spec.get("override_instance_id") or None,
    )
    if instance_error:
        return {"ok": False, "error": instance_error, "imports": []}

    address, address_error = select_eip(
        spec.get("addresses") or [],
        spec.get("dns_ip") or None,
        (instance or {}).get("Id"),
        spec.get("override_eip_allocation_id") or None,
    )
    if address_error:
        return {"ok": False, "error": address_error, "imports": []}

    security_group, security_group_error = select_security_group(instance)
    if security_group_error:
        return {"ok": False, "error": security_group_error, "imports": []}

    warnings = []
    imports: list[dict[str, str]] = []

    def add(address_name: str, import_id: str) -> None:
        if _blank(import_id) or _already(state_addresses, address_name):
            return
        imports.append({"address": address_name, "id": import_id})

    role_name = spec.get("role_name") or ""
    if instance and role_name:
        add("aws_iam_role.demo_instance", role_name)
        attached = set(spec.get("attached_policy_arns") or [])
        if SSM_POLICY_ARN in attached:
            add(
                "aws_iam_role_policy_attachment.ssm_managed_instance",
                f"{role_name}/{SSM_POLICY_ARN}",
            )
        if CLOUDWATCH_POLICY_ARN in attached:
            add(
                "aws_iam_role_policy_attachment.cloudwatch_agent",
                f"{role_name}/{CLOUDWATCH_POLICY_ARN}",
            )
        inline_name, inline_error = select_inline_policy(spec.get("inline_policies") or [])
        if inline_error:
            warnings.append(inline_error + " Terraform will create the configured policy.")
        elif inline_name:
            add(
                "aws_iam_role_policy.demo_instance_ssm_parameters",
                f"{role_name}:{inline_name}",
            )
        profile_name = profile_name_from_arn((instance or {}).get("ProfileArn") or "")
        add("aws_iam_instance_profile.demo", profile_name)

    if security_group:
        add("aws_security_group.demo", security_group["Id"])
    elif instance:
        warnings.append(
            "Adopted instance has no sirius-demo-sg-* security group. "
            "Terraform will create one and attach it."
        )

    if address:
        add("aws_eip.demo", address["AllocationId"])
        if instance and address.get("AssociationId") and address.get("InstanceId") == instance.get("Id"):
            add("aws_eip_association.demo", address["AssociationId"])

    if instance:
        add("aws_instance.demo", instance["Id"])

    if spec.get("import_key") and spec.get("key_exists"):
        add("aws_key_pair.demo[0]", KEY_PAIR_NAME)

    return {
        "ok": True,
        "error": None,
        "warnings": warnings,
        "imports": imports,
        "instance_id": (instance or {}).get("Id") or None,
        "eip_allocation_id": (address or {}).get("AllocationId") or None,
    }


def instance_id_from_state(state: dict) -> str:
    """Read aws_instance.demo's id from `terraform state pull` JSON."""
    for resource in state.get("resources") or []:
        if resource.get("mode") != "managed":
            continue
        if resource.get("type") != "aws_instance" or resource.get("name") != "demo":
            continue
        for entry in resource.get("instances") or []:
            attributes = entry.get("attributes") or {}
            if attributes.get("id"):
                return attributes["id"]
    return ""


def plan_sweep(spec: dict) -> dict:
    """List duplicate demo resources that are safe to remove after apply.

    The managed instance, its Elastic IP, its security group, and its IAM
    role/profile are never included. Names that look like the Terraform
    backend are rejected by the caller as well.
    """
    managed = spec.get("managed") or {}
    managed_instance = managed.get("instance_id") or ""
    managed_alloc = managed.get("eip_allocation_id") or ""
    managed_ip = managed.get("public_ip") or ""
    managed_sg = managed.get("security_group_id") or ""
    managed_profile = managed.get("instance_profile") or ""
    managed_role = managed.get("role_name") or ""
    if not managed_instance:
        return {"ok": False, "error": "managed instance id is required before sweeping"}

    terminate = []
    for instance in spec.get("instances") or []:
        instance_id = instance.get("Id") or ""
        if not instance_id or instance_id == managed_instance:
            continue
        if instance.get("State") in SWEEP_INSTANCE_STATES:
            terminate.append(instance_id)

    release = []
    for address in spec.get("addresses") or []:
        allocation_id = address.get("AllocationId") or ""
        if not allocation_id or allocation_id == managed_alloc:
            continue
        if managed_ip and address.get("PublicIp") == managed_ip:
            continue
        if address.get("InstanceId") == managed_instance:
            continue
        release.append(
            {
                "AllocationId": allocation_id,
                "AssociationId": address.get("AssociationId") or "",
            }
        )

    delete_security_groups = []
    for group in spec.get("security_groups") or []:
        group_id = group.get("Id") or ""
        name = group.get("Name") or ""
        if not group_id or group_id == managed_sg:
            continue
        if not name.startswith(SECURITY_GROUP_PREFIX):
            continue
        if group.get("Attached"):
            continue
        delete_security_groups.append(group_id)

    delete_profiles = []
    for profile in spec.get("profiles") or []:
        name = profile.get("Name") or ""
        if not name or name == managed_profile or profile.get("Attached"):
            continue
        if "sirius-demo-instance-profile" not in name:
            continue
        delete_profiles.append(name)

    delete_roles = []
    for role in spec.get("roles") or []:
        name = role.get("Name") or ""
        if not name or name == managed_role or role.get("Attached"):
            continue
        if "sirius-demo-instance-role" not in name:
            continue
        delete_roles.append(name)

    return {
        "ok": True,
        "error": None,
        "terminate": terminate,
        "release": release,
        "delete_security_groups": delete_security_groups,
        "delete_profiles": delete_profiles,
        "delete_roles": delete_roles,
    }


def _read_stdin() -> dict:
    raw = sys.stdin.read()
    if not raw.strip():
        return {}
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise SystemExit("expected a JSON object on stdin")
    return payload


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[1] not in {
        "plan-imports",
        "plan-sweep",
        "state-instance-id",
        "normalize-instances",
        "normalize-addresses",
    }:
        print(
            "usage: select_demo_resources.py "
            "{plan-imports|plan-sweep|state-instance-id|normalize-instances|normalize-addresses}",
            file=sys.stderr,
        )
        return 2

    payload = _read_stdin()
    command = argv[1]
    if command == "plan-imports":
        result = plan_imports(payload)
    elif command == "plan-sweep":
        result = plan_sweep(payload)
    elif command == "state-instance-id":
        result = {"id": instance_id_from_state(payload)}
    elif command == "normalize-instances":
        result = {"instances": instances_from_describe(payload)}
    else:
        result = {"addresses": addresses_from_describe(payload)}

    json.dump(result, sys.stdout)
    sys.stdout.write("\n")
    if isinstance(result, dict) and result.get("ok") is False:
        print(result.get("error") or "selection failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
