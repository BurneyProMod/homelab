#!/usr/bin/env python3
"""Validate the inventory: every file parses, then the semantic rules in
scripts/inventory_policy.py (fields, unique ids, references, IPs, backup
coverage). Exit 1 on any failure."""

import sys
from pathlib import Path

import yaml

from inventory_policy import inventory_violations

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    # Ansible YAML is covered by yamllint and ansible-lint.
    inventory = {}
    try:
        for name in ("hosts", "network", "services", "storage", "backup"):
            path = ROOT / "inventory" / f"{name}.yml"
            inventory[name] = yaml.safe_load(path.read_text()) or {}
        path = ROOT / "iac/docker/policy.yml"
        policy = yaml.safe_load(path.read_text()) or {}
    except (OSError, yaml.YAMLError) as exc:
        print(f"FAIL: {path}: {exc}")
        return 1

    problems = inventory_violations(
        inventory["hosts"], inventory["network"], inventory["services"],
        set(policy.get("stateless_stacks") or {}), inventory["storage"],
    )
    for p in problems:
        print(f"FAIL: {p}")
    if problems:
        return 1
    print("OK: inventory semantics (fields, unique, refs, ip, backup, disk)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
