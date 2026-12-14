#!/usr/bin/env python3
"""Validate the inventory: every file parses, then the semantic rules in
scripts/inventory_policy.py (fields, unique ids, references, IPs, backup
coverage). Exit 1 on any failure."""

import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from inventory_policy import inventory_violations  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]

FILES = [
    Path("inventory/hosts.yml"),
    Path("inventory/services.yml"),
    Path("inventory/network.yml"),
    Path("inventory/storage.yml"),
    Path("inventory/backup.yml"),
    Path("iac/ansible/requirements.yml"),
    Path("iac/ansible/playbooks/update-proxmox.yml"),
    Path("iac/ansible/roles/proxmox_guest_update/defaults/main.yml"),
    Path("iac/ansible/roles/proxmox_guest_update/tasks/main.yml"),
]


def main() -> int:
    failed = False
    for f in FILES:
        if not (ROOT / f).exists():
            print(f"MISSING: {f}")
            failed = True
            continue
        try:
            with (ROOT / f).open() as fh:
                yaml.safe_load(fh)
            print(f"OK: {f}")
        except Exception as exc:
            print(f"FAIL: {f}: {exc}")
            failed = True
    if failed:
        return 1
    load = lambda f: yaml.safe_load((ROOT / f).read_text()) or {}  # noqa: E731
    stateless = set((load("iac/docker/policy.yml").get("stateless_stacks") or {}))
    problems = inventory_violations(load("inventory/hosts.yml"), load("inventory/network.yml"),
                                    load("inventory/services.yml"), stateless,
                                    load("inventory/storage.yml"))
    for p in problems:
        print(f"FAIL: {p}")
    if problems:
        return 1
    print("OK: inventory semantics (fields, unique, refs, ip, backup, disk)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
