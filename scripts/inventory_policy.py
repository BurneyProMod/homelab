"""Semantic checks of inventory/*.yml (run by scripts/validate-inventory.py).

inventory_violations(hosts, network, services, stateless) returns one line
per problem:
  fields    required fields on physical hosts, guests and services
  unique    host ids, guest ids, service names, address entries, backup labels
  refs      guest node is a cluster node; cluster nodes, HA resources and VIP
            nodes exist; service host/node/public_host and group members exist
  ip        addresses are IPv4; static and observed LAN addresses are inside
            the LAN and used once; a DHCP guest records ip_observed; an
            addresses entry named lxc-N/vm-N/<host id> has that host's address
  backup    a host that runs a stack with state (not in `stateless`) has
            backup sources; backup.type docker only on hosts with stacks
  disk      storage.yml burndev disks are the hosts.yml burndev disks, by
            serial (device letters change between boots)
Stack directories themselves are checked by scripts/check-policy.py.
"""
from __future__ import annotations

import collections
import ipaddress
import re

PHYSICAL_FIELDS = ("id", "name", "ip", "role")
GUEST_FIELDS = ("id", "name", "node", "state", "ip", "role", "verified")
SERVICE_FIELDS = ("name", "host", "runtime", "endpoint", "state", "data_class",
                  "importance", "backup_status", "verified")
GUEST_STATES = {"running", "stopped"}
SERVICE_STATES = {"running", "stopped", "unknown"}


def _ip(value) -> ipaddress.IPv4Address | None:
    try:
        return ipaddress.IPv4Address(str(value))
    except ValueError:
        return None


def inventory_violations(hosts: dict, network: dict, services: dict,
                         stateless: set[str] | frozenset = frozenset(),
                         storage: dict | None = None) -> list[str]:
    out: list[str] = []
    phys = hosts.get("physical_hosts") or []
    guests = [(kind, g) for kind in ("lxc", "vm") for g in (hosts.get("guests") or {}).get(kind) or []]
    cluster = hosts.get("proxmox_cluster") or {}
    svcs = services.get("services") or []

    # fields
    for p in phys:
        out += [f"fields: physical host {p.get('id', '?')}: no {f}" for f in PHYSICAL_FIELDS if f not in p]
    for kind, g in guests:
        out += [f"fields: {kind} {g.get('id', '?')}: no {f}" for f in GUEST_FIELDS if f not in g]
        if g.get("state") not in GUEST_STATES:
            out.append(f"fields: {kind} {g.get('id', '?')}: state {g.get('state')!r} "
                       f"is not one of {sorted(GUEST_STATES)}")
    for s in svcs:
        out += [f"fields: service {s.get('name', '?')}: no {f}" for f in SERVICE_FIELDS if f not in s]
        if s.get("state") not in SERVICE_STATES:
            out.append(f"fields: service {s.get('name', '?')}: state {s.get('state')!r} "
                       f"is not one of {sorted(SERVICE_STATES)}")

    # unique
    def dups(kind: str, values) -> None:
        for v, n in sorted(collections.Counter(values).items(), key=str):
            if n > 1:
                out.append(f"unique: {kind} {v!r} appears {n} times")
    dups("physical host id", [p.get("id") for p in phys])
    dups("guest id", [g.get("id") for _, g in guests])
    dups("service name", [s.get("name") for s in svcs])
    dups("network.yml addresses ip", [a.get("ip") for a in network.get("addresses") or []])
    dups("backup label", [(x.get("backup") or {}).get("label") for x in phys + [g for _, g in guests]
                          if (x.get("backup") or {}).get("label")])

    # refs
    phys_ids = {p.get("id") for p in phys}
    by_id = {g.get("id"): (kind, g) for kind, g in guests}
    nodes = cluster.get("nodes") or []
    out += [f"refs: proxmox_cluster node {n!r} is not a physical host" for n in nodes if n not in phys_ids]
    for kind, g in guests:
        if g.get("node") not in nodes:
            out.append(f"refs: {kind} {g.get('id')}: node {g.get('node')!r} is not a cluster node")
    for r in cluster.get("ha_resources") or []:
        t, _, i = str(r.get("guest", "")).partition(":")
        want = {"ct": "lxc", "vm": "vm"}.get(t)
        if not (i.isdigit() and by_id.get(int(i), (None,))[0] == want):
            out.append(f"refs: HA resource {r.get('guest')!r} is not an inventory guest")
    host_names = phys_ids | {f"{kind}-{g.get('id')}" for kind, g in guests} | {"k3s-cluster"}
    svc_names = {s.get("name") for s in svcs}
    edge = {p.get("host") for p in network.get("public_hosts") or []}
    for s in svcs:
        name = s.get("name")
        for h in (x.strip() for x in str(s.get("host", "")).split("/")):
            if h not in host_names:
                out.append(f"refs: service {name}: host {h!r} is not in inventory/hosts.yml")
        m = re.fullmatch(r"(lxc|vm)-(\d+)", str(s.get("host", "")))
        if m and "node" in s and int(m.group(2)) in by_id:
            gnode = by_id[int(m.group(2))][1].get("node")
            if s["node"] != gnode:
                out.append(f"refs: service {name}: node {s['node']!r}, but {s['host']} is on {gnode!r}")
        ph = s.get("public_host")
        if ph and not str(ph).startswith("*.") and ph not in edge:
            out.append(f"refs: service {name}: public_host {ph!r} is not a Caddy site "
                       f"(network.yml public_hosts)")
    for grp in services.get("service_groups") or []:
        for m_ in grp.get("members") or []:
            if m_ not in svc_names:
                out.append(f"refs: service_groups {grp.get('name')}: member {m_!r} is not a service")
    vips = network.get("vip") or []
    for vip in [vips] if isinstance(vips, dict) else vips:
        for role_node in vip.get("nodes") or []:
            for desc in role_node.values():
                m = re.fullmatch(r"(lxc|vm)-(\d+) on (\S+)", str(desc))
                if not m:
                    out.append(f"refs: vip {vip.get('address')}: node {desc!r} is not '<lxc|vm>-N on <node>'")
                    continue
                g = by_id.get(int(m.group(2)))
                if not g or g[0] != m.group(1) or g[1].get("node") != m.group(3):
                    out.append(f"refs: vip {vip.get('address')}: {desc!r} does not match inventory/hosts.yml")

    # ip
    lan = ipaddress.ip_network((network.get("lan") or {}).get("cidr", "0.0.0.0/0"))
    users: dict[str, list[str]] = collections.defaultdict(list)
    for p in phys:
        if _ip(p.get("ip")) is None:
            out.append(f"ip: physical host {p.get('id')}: {p.get('ip')!r} is not an IPv4 address")
        else:
            users[str(p["ip"])].append(str(p.get("id")))
    for kind, g in guests:
        gid = f"{kind}-{g.get('id')}"
        if g.get("ip") == "dhcp":
            if not g.get("ip_observed"):
                out.append(f"ip: {gid}: ip is dhcp but no ip_observed is recorded")
            lan_ips = [g.get("ip_observed")] if g.get("ip_observed") else []
        else:
            lan_ips = [g.get("ip")]
        for ip in lan_ips:
            if _ip(ip) is None:
                out.append(f"ip: {gid}: {ip!r} is not an IPv4 address")
            else:
                users[str(ip)].append(gid)
        for ip in g.get("extra_ips") or []:  # other bridges, not on the LAN
            if _ip(ip) is None:
                out.append(f"ip: {gid}: extra_ips {ip!r} is not an IPv4 address")
    for ip, who in sorted(users.items()):
        if _ip(ip) not in lan:
            out.append(f"ip: {', '.join(who)}: {ip} is outside the LAN {lan}")
        if len(who) > 1:
            out.append(f"ip: {ip} is used by {', '.join(who)}")
    inv_ip = {p.get("id"): {str(p.get("ip"))} for p in phys}
    inv_ip |= {f"{kind}-{g.get('id')}": {str(g.get("ip")), str(g.get("ip_observed"))} for kind, g in guests}
    for a in network.get("addresses") or []:
        if _ip(a.get("ip")) is None:
            out.append(f"ip: network.yml addresses {a.get('ip')!r} is not an IPv4 address")
            continue
        m = re.match(r"((?:lxc|vm)-\d+)\b", str(a.get("host", "")))
        key = m.group(1) if m else a.get("host")
        if key in inv_ip and str(a["ip"]) not in inv_ip[key]:
            out.append(f"ip: network.yml addresses {a['ip']} ({a.get('host')}): "
                       f"inventory/hosts.yml has {' / '.join(sorted(inv_ip[key] - {'None'}))}")

    # backup
    for kind, x in [("physical host", p) for p in phys] + list(guests):
        xid = x.get("id")
        stateful = [s for s in x.get("stacks") or [] if s not in stateless]
        b = x.get("backup") or {}
        if stateful and not b.get("sources"):
            out.append(f"backup: {kind} {xid}: runs {', '.join(stateful)} but has no backup sources")
        if b.get("type") == "docker" and not x.get("stacks"):
            out.append(f"backup: {kind} {xid}: backup type docker but no stacks")

    # disk
    if storage is not None:
        recorded = {d.get("serial") for p in phys if p.get("id") == "burndev" for d in p.get("disks") or []}
        listed = [d for d in storage.get("burndev_data_disks") or []] + [storage.get("burndev_boot_disk") or {}]
        for d in listed:
            if not d.get("serial"):
                out.append(f"disk: storage.yml burndev disk {d.get('id', 'boot')}: no serial "
                           f"(device {d.get('device')!r} is not stable across boots)")
            elif d["serial"] not in recorded:
                out.append(f"disk: storage.yml serial {d['serial']} is not a burndev disk in hosts.yml")
        for ser in sorted(recorded - {d.get("serial") for d in listed}, key=str):
            out.append(f"disk: hosts.yml burndev disk {ser} is missing from storage.yml")
    return out
