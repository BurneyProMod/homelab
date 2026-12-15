#!/usr/bin/env python3
"""Validate YAML inventory files."""

import sys
from pathlib import Path

import yaml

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
        if not f.exists():
            print(f"MISSING: {f}")
            failed = True
            continue
        try:
            with f.open() as fh:
                yaml.safe_load(fh)
            print(f"OK: {f}")
        except Exception as exc:
            print(f"FAIL: {f}: {exc}")
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
