#!/usr/bin/env python3
"""Offline consistency check of the Ansible inventory (run by make validate).

inventory/hosts.yml (repo root) is the only source of hosts and addresses.
This checks that the Ansible files that refer to hosts by name agree with it:
  - iac/ansible/inventory/homelab.py builds (cluster query skipped);
  - every host named in inventory/groups.yml and host_vars/ exists there;
  - every address in inventory/bootstrap.yml is a recorded address;
  - no host_vars file sets ansible_user or ansible_host: the login is
    `ssh_user` and the address `ip` in inventory/hosts.yml.
"""

import json
import os
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
ANSIBLE_INV = ROOT / "iac" / "ansible" / "inventory"


def hosts_in(group):
    """All host names under a static YAML inventory group, recursively."""
    names = set((group or {}).get("hosts") or {})
    for child in ((group or {}).get("children") or {}).values():
        names |= hosts_in(child)
    return names


def main():
    errors = []
    env = dict(os.environ, HOMELAB_INVENTORY_LIVE="0")
    out = subprocess.run(
        [sys.executable, str(ANSIBLE_INV / "homelab.py"), "--list"],
        capture_output=True, text=True, env=env,
    )
    if out.returncode != 0:
        print(f"FAIL: homelab.py --list: {out.stderr.strip()}")
        return 1
    generated = set(json.loads(out.stdout)["_meta"]["hostvars"])

    with (ANSIBLE_INV / "groups.yml").open() as fh:
        grouped = hosts_in(yaml.safe_load(fh)["all"])
    for name in sorted(grouped - generated):
        errors.append(f"groups.yml names {name}, which inventory/hosts.yml does not record")

    for f in sorted((ANSIBLE_INV / "host_vars").glob("*.yml")):
        if f.stem not in generated:
            errors.append(f"host_vars/{f.name} is for {f.stem}, which inventory/hosts.yml does not record")
        hv = yaml.safe_load(f.read_text()) or {}
        for key, field in (("ansible_user", "ssh_user"), ("ansible_host", "ip")):
            if key in hv:
                errors.append(f"host_vars/{f.name} sets {key}; record `{field}` on the host "
                              f"in inventory/hosts.yml instead")

    with (ROOT / "inventory" / "hosts.yml").open() as fh:
        source = yaml.safe_load(fh)
    recorded = {h["ip"] for h in source["physical_hosts"] if h.get("ip")}
    for kind in ("lxc", "vm"):
        recorded |= {
            g[key]
            for g in source["guests"].get(kind, [])
            for key in ("ip", "ip_observed")  # ip_observed: DHCP guests
            if g.get(key)
        }
    with (ANSIBLE_INV / "bootstrap.yml").open() as fh:
        bootstrap = yaml.safe_load(fh)["all"]

    def walk(group):
        for name, hv in ((group or {}).get("hosts") or {}).items():
            yield name, (hv or {}).get("ansible_host")
        for child in ((group or {}).get("children") or {}).values():
            yield from walk(child)

    for name, ip in walk(bootstrap):
        if ip not in recorded:
            errors.append(f"bootstrap.yml: {name} uses {ip}, which inventory/hosts.yml does not record")

    for e in errors:
        print(f"FAIL: {e}")
    if not errors:
        print(f"OK: ansible inventory ({len(generated)} hosts, {len(grouped)} grouped)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
