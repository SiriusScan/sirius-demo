#!/usr/bin/env python3
"""Tests for demo state adoption, Elastic IP safety, and orphan sweeps."""

from __future__ import annotations

import json
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "lib"))
sys.path.insert(0, str(ROOT / "scripts"))

from select_demo_resources import (  # noqa: E402
    addresses_from_describe,
    instance_id_from_state,
    instances_from_describe,
    plan_imports,
    plan_sweep,
    select_eip,
    select_instance,
)
import assert_plan_preserves_eip as eip_guard  # noqa: E402


def instance(instance_id, ip="", state="running", profile="", groups=None):
    groups = groups or [("sg-demo", "sirius-demo-sg-abcdef0123456789abcdef01")]
    return {
        "Id": instance_id,
        "State": state,
        "Launch": "2026-12-01T00:00:00Z",
        "Ip": ip,
        "KeyName": "sirius-demo-key",
        "ProfileArn": profile,
        "SecurityGroupIds": [group[0] for group in groups],
        "SecurityGroupNames": [group[1] for group in groups],
        "Tags": {"Project": "SiriusDemo", "Name": "sirius-demo"},
    }


def address(allocation_id, ip, instance_id="", association_id=""):
    return {
        "AllocationId": allocation_id,
        "AssociationId": association_id,
        "PublicIp": ip,
        "InstanceId": instance_id,
    }


class SelectInstanceTest(unittest.TestCase):
    def test_dns_match_beats_another_running_instance(self):
        chosen, error = select_instance(
            [
                instance("i-new", "203.0.113.20"),
                instance("i-live", "203.0.113.10"),
            ],
            dns_ip="203.0.113.10",
        )
        self.assertIsNone(error)
        self.assertEqual(chosen["Id"], "i-live")

    def test_dns_match_uses_associated_eip_when_public_ip_is_empty(self):
        chosen, error = select_instance(
            [instance("i-live", "")],
            addresses=[address("eipalloc-1", "203.0.113.10", "i-live", "eipassoc-1")],
            dns_ip="203.0.113.10",
        )
        self.assertIsNone(error)
        self.assertEqual(chosen["Id"], "i-live")

    def test_stopped_dns_instance_wins_over_a_different_running_instance(self):
        chosen, error = select_instance(
            [
                instance("i-other", "203.0.113.20", state="running"),
                instance("i-live", "", state="stopped"),
            ],
            addresses=[address("eipalloc-1", "203.0.113.10", "i-live", "eipassoc-1")],
            dns_ip="203.0.113.10",
        )
        self.assertIsNone(error)
        self.assertEqual(chosen["Id"], "i-live")

    def test_multiple_instances_without_dns_match_are_rejected(self):
        chosen, error = select_instance(
            [instance("i-a", "203.0.113.1"), instance("i-b", "203.0.113.2")],
            dns_ip="198.51.100.9",
        )
        self.assertIsNone(chosen)
        self.assertIn("instance_id", error)

    def test_single_running_instance_is_used_when_dns_is_absent(self):
        chosen, error = select_instance([instance("i-only", "203.0.113.10")])
        self.assertIsNone(error)
        self.assertEqual(chosen["Id"], "i-only")

    def test_override_must_exist(self):
        chosen, error = select_instance([instance("i-only", "203.0.113.10")], override_id="i-missing")
        self.assertIsNone(chosen)
        self.assertIn("i-missing", error)


class SelectEipTest(unittest.TestCase):
    def test_dns_address_wins_over_a_different_instance_eip(self):
        chosen, error = select_eip(
            [
                address("eipalloc-instance", "203.0.113.20", "i-live", "eipassoc-b"),
                address("eipalloc-dns", "203.0.113.10", "i-live", "eipassoc-a"),
            ],
            dns_ip="203.0.113.10",
            instance_id="i-live",
        )
        self.assertIsNone(error)
        self.assertEqual(chosen["AllocationId"], "eipalloc-dns")

    def test_multiple_unmatched_eips_are_rejected(self):
        chosen, error = select_eip(
            [
                address("eipalloc-a", "203.0.113.1"),
                address("eipalloc-b", "203.0.113.2"),
            ]
        )
        self.assertIsNone(chosen)
        self.assertIn("eip_allocation_id", error)


class PlanImportsTest(unittest.TestCase):
    def spec(self, **overrides):
        base = {
            "instances": [
                instance(
                    "i-live",
                    "203.0.113.10",
                    profile="arn:aws:iam::463192224457:instance-profile/sirius-demo-instance-profile-aaa",
                )
            ],
            "addresses": [address("eipalloc-1", "203.0.113.10", "i-live", "eipassoc-1")],
            "dns_ip": "203.0.113.10",
            "import_key": True,
            "key_exists": True,
            "role_name": "sirius-demo-instance-role-aaa",
            "inline_policies": ["sirius-demo-ssm-parameters-bbb"],
            "attached_policy_arns": [
                "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
                "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy",
            ],
            "state_addresses": [],
        }
        base.update(overrides)
        return base

    def addresses(self, plan):
        return [item["address"] for item in plan["imports"]]

    def test_adopts_live_stack_without_duplicating_it(self):
        plan = plan_imports(self.spec())
        self.assertTrue(plan["ok"], plan.get("error"))
        self.assertEqual(
            self.addresses(plan),
            [
                "aws_iam_role.demo_instance",
                "aws_iam_role_policy_attachment.ssm_managed_instance",
                "aws_iam_role_policy_attachment.cloudwatch_agent",
                "aws_iam_role_policy.demo_instance_ssm_parameters",
                "aws_iam_instance_profile.demo",
                "aws_security_group.demo",
                "aws_eip.demo",
                "aws_eip_association.demo",
                "aws_instance.demo",
                "aws_key_pair.demo[0]",
            ],
        )
        imported = {item["address"]: item["id"] for item in plan["imports"]}
        self.assertEqual(imported["aws_instance.demo"], "i-live")
        self.assertEqual(imported["aws_eip.demo"], "eipalloc-1")
        self.assertEqual(imported["aws_eip_association.demo"], "eipassoc-1")
        self.assertEqual(imported["aws_key_pair.demo[0]"], "sirius-demo-key")
        self.assertEqual(
            imported["aws_iam_role_policy.demo_instance_ssm_parameters"],
            "sirius-demo-instance-role-aaa:sirius-demo-ssm-parameters-bbb",
        )

    def test_skips_resources_already_in_state(self):
        plan = plan_imports(self.spec(state_addresses=["aws_instance.demo", "aws_eip.demo"]))
        self.assertNotIn("aws_instance.demo", self.addresses(plan))
        self.assertNotIn("aws_eip.demo", self.addresses(plan))
        self.assertIn("aws_security_group.demo", self.addresses(plan))

    def test_does_not_import_key_when_ssh_is_disabled(self):
        plan = plan_imports(self.spec(import_key=False))
        self.assertNotIn("aws_key_pair.demo[0]", self.addresses(plan))

    def test_empty_account_imports_nothing(self):
        plan = plan_imports(
            {
                "instances": [],
                "addresses": [],
                "import_key": True,
                "key_exists": False,
                "state_addresses": [],
            }
        )
        self.assertTrue(plan["ok"])
        self.assertEqual(plan["imports"], [])

    def test_ambiguous_instances_import_nothing(self):
        plan = plan_imports(
            self.spec(
                instances=[instance("i-a", "203.0.113.1"), instance("i-b", "203.0.113.2")],
                dns_ip="198.51.100.9",
                addresses=[],
            )
        )
        self.assertFalse(plan["ok"])
        self.assertEqual(plan["imports"], [])


class SweepTest(unittest.TestCase):
    def test_sweep_keeps_managed_resources_and_backend_is_not_a_target(self):
        plan = plan_sweep(
            {
                "instances": [
                    {"Id": "i-live", "State": "running"},
                    {"Id": "i-old", "State": "running"},
                    {"Id": "i-stopped", "State": "stopped"},
                ],
                "addresses": [
                    address("eipalloc-live", "203.0.113.10", "i-live", "eipassoc-live"),
                    address("eipalloc-old", "203.0.113.20", "i-old", "eipassoc-old"),
                ],
                "security_groups": [
                    {"Id": "sg-live", "Name": "sirius-demo-sg-live", "Attached": True},
                    {"Id": "sg-old", "Name": "sirius-demo-sg-old", "Attached": False},
                    {"Id": "sg-other", "Name": "unrelated", "Attached": False},
                ],
                "profiles": [
                    {"Name": "sirius-demo-instance-profile-live", "Attached": True},
                    {"Name": "sirius-demo-instance-profile-old", "Attached": False},
                ],
                "roles": [
                    {"Name": "sirius-demo-instance-role-live", "Attached": True},
                    {"Name": "sirius-demo-instance-role-old", "Attached": False},
                ],
                "managed": {
                    "instance_id": "i-live",
                    "eip_allocation_id": "eipalloc-live",
                    "public_ip": "203.0.113.10",
                    "security_group_id": "sg-live",
                    "instance_profile": "sirius-demo-instance-profile-live",
                    "role_name": "sirius-demo-instance-role-live",
                },
            }
        )
        self.assertTrue(plan["ok"])
        self.assertEqual(plan["terminate"], ["i-old", "i-stopped"])
        self.assertEqual([item["AllocationId"] for item in plan["release"]], ["eipalloc-old"])
        self.assertEqual(plan["delete_security_groups"], ["sg-old"])
        self.assertEqual(plan["delete_profiles"], ["sirius-demo-instance-profile-old"])
        self.assertEqual(plan["delete_roles"], ["sirius-demo-instance-role-old"])
        blob = json.dumps(plan)
        self.assertNotIn("sirius-demo-tfstate", blob)
        self.assertNotIn("sirius-demo-tflock", blob)

    def test_sweep_keeps_eip_by_public_ip_when_allocation_id_is_unknown(self):
        plan = plan_sweep(
            {
                "instances": [{"Id": "i-live", "State": "running"}],
                "addresses": [address("eipalloc-live", "203.0.113.10", "i-live", "eipassoc-live")],
                "managed": {"instance_id": "i-live", "public_ip": "203.0.113.10"},
            }
        )
        self.assertEqual(plan["release"], [])

    def test_sweep_refuses_without_a_managed_instance(self):
        plan = plan_sweep({"instances": [{"Id": "i-live", "State": "running"}], "managed": {}})
        self.assertFalse(plan["ok"])


class AwsShapeTest(unittest.TestCase):
    def test_normalizes_describe_responses_and_state(self):
        instances = instances_from_describe(
            {
                "Reservations": [
                    {
                        "Instances": [
                            {
                                "InstanceId": "i-live",
                                "State": {"Name": "running"},
                                "PublicIpAddress": "203.0.113.10",
                                "KeyName": "sirius-demo-key",
                                "IamInstanceProfile": {
                                    "Arn": "arn:aws:iam::463192224457:instance-profile/sirius-demo-instance-profile-aaa"
                                },
                                "SecurityGroups": [
                                    {"GroupId": "sg-1", "GroupName": "sirius-demo-sg-aaa"}
                                ],
                                "Tags": [{"Key": "Project", "Value": "SiriusDemo"}],
                            }
                        ]
                    }
                ]
            }
        )
        self.assertEqual(instances[0]["ProfileArn"].rsplit("/", 1)[-1], "sirius-demo-instance-profile-aaa")
        addresses = addresses_from_describe(
            {
                "Addresses": [
                    {
                        "AllocationId": "eipalloc-1",
                        "AssociationId": "eipassoc-1",
                        "PublicIp": "203.0.113.10",
                        "InstanceId": "i-live",
                    }
                ]
            }
        )
        self.assertEqual(addresses[0]["AllocationId"], "eipalloc-1")
        state_id = instance_id_from_state(
            {
                "resources": [
                    {
                        "mode": "managed",
                        "type": "aws_instance",
                        "name": "demo",
                        "instances": [{"attributes": {"id": "i-live"}}],
                    }
                ]
            }
        )
        self.assertEqual(state_id, "i-live")


class PlanGuardTest(unittest.TestCase):
    def test_rejects_eip_replacement_and_allows_instance_replacement(self):
        self.assertIsNotNone(
            eip_guard.deletion_error(
                {"resource_changes": [{"address": "aws_eip.demo", "change": {"actions": ["delete", "create"]}}]}
            )
        )
        self.assertIsNone(
            eip_guard.deletion_error(
                {
                    "resource_changes": [
                        {"address": "aws_eip.demo", "change": {"actions": ["no-op"]}},
                        {"address": "aws_instance.demo", "change": {"actions": ["delete", "create"]}},
                    ]
                }
            )
        )
        self.assertIsNone(eip_guard.deletion_error({"resource_changes": []}))

    def test_cli_exits_nonzero_on_destroy(self):
        path = ROOT / "tests" / "_plan.json"
        path.write_text(
            json.dumps(
                {"resource_changes": [{"address": "aws_eip.demo", "change": {"actions": ["delete"]}}]}
            ),
            encoding="utf-8",
        )
        self.addCleanup(path.unlink)
        completed = subprocess.run(
            [sys.executable, str(ROOT / "scripts" / "assert_plan_preserves_eip.py"), str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(completed.returncode, 1)
        self.assertIn("aws_eip.demo", completed.stderr)


if __name__ == "__main__":
    unittest.main()
