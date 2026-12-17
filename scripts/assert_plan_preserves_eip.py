#!/usr/bin/env python3
"""Fail if a saved Terraform plan would destroy or replace the demo Elastic IP.

The address behind scan.opensecurity.com has to stay attached to state.
Replacing aws_eip.demo would allocate a new address and orphan the live one.
"""

from __future__ import annotations

import json
import sys


def eip_actions(plan: dict) -> list[str] | None:
    for change in plan.get("resource_changes") or []:
        if change.get("address") == "aws_eip.demo":
            actions = (change.get("change") or {}).get("actions") or []
            return list(actions)
    return None


def deletion_error(plan: dict) -> str | None:
    actions = eip_actions(plan)
    if actions is None or "delete" not in actions:
        return None
    return (
        "Terraform plan would destroy aws_eip.demo "
        f"(actions={actions}). Refusing to apply because that drops the "
        "static address for scan.opensecurity.com and can orphan the live Elastic IP."
    )


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(f"usage: {argv[0]} plan.json", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as handle:
        plan = json.load(handle)
    error = deletion_error(plan)
    if error:
        print(error, file=sys.stderr)
        return 1
    print("Plan keeps aws_eip.demo.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
