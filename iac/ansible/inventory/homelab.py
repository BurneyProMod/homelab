#!/usr/bin/env python3
"""Build the Ansible inventory from the repository's inventory/hosts.yml.

This is the only place Ansible learns hosts and addresses; inventory/groups.yml
adds role groups by name only, and host_vars/group_vars hold connection quirks.

Physical hosts (physical_hosts) become hosts named by their id with
ansible_host set to their ip, in group "physical"; the Proxmox cluster nodes
are also in group "proxmox" and connect as the ansible admin user.

Proxmox guests come from guests.lxc / guests.vm as lxc-<vmid> / vm-<vmid>. Their node and run state
are then checked against the live cluster (pvesh /cluster/resources, over SSH
as the ansible admin user), because HA can move a guest and the records can
drift. Live state wins; every difference from the records is printed to stderr
so it gets fixed in hosts.yml rather than hidden. HA-managed guests moving node
is expected and not reported.

HOMELAB_INVENTORY_LIVE=0 skips the cluster query (offline validation, or to
use the recorded values knowingly). If no node answers, the inventory fails:
a guest's recorded node may be stale, and acting on it would be a guess.

Groups besides the per-type/state ones: physical, proxmox (nodes),
stack_hosts, and k3s_guests (role: k3s in hosts.yml).
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

import yaml

SOURCE = Path(__file__).resolve().parents[3] / "inventory" / "hosts.yml"
STACKS_ROOT = Path(__file__).resolve().parents[2] / "docker"
GROUP_VARS = Path(__file__).resolve().parent / "group_vars" / "all.yml"


def warn(msg):
    print(f"homelab inventory: {msg}", file=sys.stderr)


def query_cluster(node_addresses):
    """Return ({vmid: resource}, {vmid of HA-managed guests}) or (None, None)."""
    with GROUP_VARS.open() as fh:
        admin = yaml.safe_load(fh)
    user = admin["ansible_admin_user"]
    key = os.path.expanduser(admin["ansible_admin_key"])
    for address in node_addresses:
        cmd = [
            "ssh", "-i", key, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5", f"{user}@{address}",
            "sudo -n pvesh get /cluster/resources --type vm --output-format json",
        ]
        try:
            out = subprocess.run(
                cmd, capture_output=True, text=True, timeout=20, check=True
            ).stdout
            resources = json.loads(out)
        except (OSError, subprocess.SubprocessError, ValueError):
            continue
        live = {int(r["vmid"]): r for r in resources if "vmid" in r and not r.get("template")}
        ha = {vmid for vmid, r in live.items() if r.get("hastate")}
        return live, ha
    return None, None


def add_stacks(name, record, stack_dir, hostvars, groups):
    """Compose stacks managed on this host: iac/docker/<stack_dir>/<stack>/, else iac/docker/_shared/<stack>/."""
    stacks = record.get("stacks") or []
    if not stacks:
        return
    missing = [
        s for s in stacks
        if not (STACKS_ROOT / stack_dir / s / "compose.yaml").exists()
        and not (STACKS_ROOT / "_shared" / s / "compose.yaml").exists()
    ]
    if missing:
        raise ValueError(f"{name}: no iac/docker/{stack_dir}/<stack>/compose.yaml for {missing}")
    hostvars[name]["homelab_stacks"] = list(stacks)
    hostvars[name]["homelab_stack_dir"] = stack_dir
    groups["stack_hosts"]["hosts"].append(name)


def build_inventory():
    with SOURCE.open() as fh:
        source = yaml.safe_load(fh)

    node_names = source["proxmox_cluster"]["nodes"]
    nodes = {
        host["id"]: host["ip"]
        for host in source["physical_hosts"]
        if host["id"] in node_names
    }
    missing_nodes = set(node_names) - set(nodes)
    if missing_nodes:
        raise ValueError(f"missing Proxmox node addresses: {sorted(missing_nodes)}")

    groups = {
        name: {"hosts": []}
        for name in (
            "physical",
            "proxmox",
            "proxmox_guests",
            "proxmox_guests_running",
            "proxmox_guests_stopped",
            "proxmox_lxcs",
            "proxmox_lxcs_running",
            "proxmox_lxcs_stopped",
            "proxmox_vms",
            "proxmox_vms_running",
            "proxmox_vms_stopped",
            "stack_hosts",
            "k3s_guests",
        )
    }
    hostvars = {}
    seen_vmids = set()

    for host in source["physical_hosts"]:
        name = host["id"]
        if not host.get("ip"):
            raise ValueError(f"physical host {name} has no ip")
        hostvars[name] = {"ansible_host": host["ip"]}
        if host.get("ssh_user") and name not in nodes:
            # the login recorded in inventory/hosts.yml (Proxmox nodes use the
            # Ansible admin user below)
            hostvars[name]["ansible_user"] = host["ssh_user"]
        groups["physical"]["hosts"].append(name)
        add_stacks(name, host, name, hostvars, groups)
        if name in nodes:
            hostvars[name].update(
                {
                    "ansible_user": "{{ ansible_admin_user }}",
                    "ansible_ssh_private_key_file": "{{ ansible_admin_key }}",
                }
            )
            groups["proxmox"]["hosts"].append(name)

    live, ha = (None, None)
    if os.environ.get("HOMELAB_INVENTORY_LIVE", "1") != "0":
        live, ha = query_cluster(nodes.values())
        if live is None:
            raise ValueError(
                "no Proxmox node answered pvesh /cluster/resources, so where guests run is unknown; "
                "HOMELAB_INVENTORY_LIVE=0 uses the recorded node and state instead"
            )

    for guest_type in ("lxc", "vm"):
        for guest in source["guests"].get(guest_type, []):
            vmid = int(guest["id"])
            if vmid in seen_vmids:
                raise ValueError(f"duplicate Proxmox VMID: {vmid}")
            seen_vmids.add(vmid)

            node = guest["node"]
            if node not in nodes:
                raise ValueError(f"VMID {vmid} has unknown node: {node}")
            state = guest["state"]
            if state not in ("running", "stopped"):
                raise ValueError(f"VMID {vmid} has unsupported state: {state}")

            if live is not None:
                actual = live.get(vmid)
                if actual is None:
                    warn(f"VMID {vmid} ({guest['name']}) is recorded but not in the cluster; left out")
                    continue
                live_node = actual.get("node", node)
                if live_node not in nodes:
                    raise ValueError(f"VMID {vmid} is on node {live_node}, which has no recorded address")
                if live_node != node:
                    if vmid not in ha:
                        warn(f"VMID {vmid} recorded on {node}, running on {live_node}")
                    node = live_node
                live_state = "running" if actual.get("status") == "running" else "stopped"
                if live_state != state:
                    warn(f"VMID {vmid} recorded {state}, actually {live_state}")
                    state = live_state

            name = f"{guest_type}-{vmid}"
            is_lxc = guest_type == "lxc"
            if not is_lxc and guest.get("ip") in (None, "", "dhcp"):
                raise ValueError(f"VMID {vmid} needs a static Ansible address")

            hostvars[name] = {
                "ansible_connection": (
                    "community.proxmox.proxmox_pct_remote"
                    if is_lxc
                    else "ansible.builtin.ssh"
                ),
                "ansible_host": nodes[node] if is_lxc else guest["ip"],
                # LXCs: pct on the node as the admin user. VMs: SSH straight to
                # the guest as the same admin user (passwordless sudo).
                "ansible_user": "{{ ansible_admin_user }}",
                "ansible_ssh_private_key_file": "{{ ansible_admin_key }}",
                "proxmox_guest_name": guest["name"],
                "proxmox_node": node,
                "proxmox_node_address": nodes[node],
                "proxmox_state": state,
                "proxmox_vmid": vmid,
            }

            plural = "lxcs" if is_lxc else "vms"
            if guest.get("role") == "k3s":
                groups["k3s_guests"]["hosts"].append(name)
            groups[f"proxmox_{plural}"]["hosts"].append(name)
            groups[f"proxmox_{plural}_{state}"]["hosts"].append(name)
            if state == "running":
                add_stacks(name, guest, guest["name"], hostvars, groups)

    if live is not None:
        for vmid in sorted(set(live) - seen_vmids):
            warn(f"VMID {vmid} ({live[vmid].get('name')}) exists in the cluster but is not recorded")

    groups["proxmox_guests"]["children"] = ["proxmox_lxcs", "proxmox_vms"]
    groups["proxmox_guests_running"]["children"] = [
        "proxmox_lxcs_running",
        "proxmox_vms_running",
    ]
    groups["proxmox_guests_stopped"]["children"] = [
        "proxmox_lxcs_stopped",
        "proxmox_vms_stopped",
    ]
    return {"_meta": {"hostvars": hostvars}, **groups}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--host")
    args = parser.parse_args()

    try:
        inventory = build_inventory()
    except (KeyError, OSError, TypeError, ValueError, yaml.YAMLError) as exc:
        print(f"homelab inventory: {exc}", file=sys.stderr)
        return 1

    if args.host:
        result = inventory["_meta"]["hostvars"].get(args.host, {})
    else:
        result = inventory
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
