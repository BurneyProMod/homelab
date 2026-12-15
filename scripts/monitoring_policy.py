"""Monitoring consistency checks (used by scripts/check-policy.py).

Dashboards, scrape config and inventory are edited by hand in three places;
these checks keep them from drifting apart silently:

  selector_violations  every `job="X"` / `instance="Y"` a dashboard query
                       names exists in prometheus.yml. A query on a retired
                       target returns nothing, and inside `or` that hides a
                       red tile forever instead of failing.
  icmp_violations      every always-on host and guest in inventory/hosts.yml
                       (and the Caddy VIP) is pinged by blackbox-icmp, unless
                       the inventory says `monitoring: {icmp: false, reason}`;
                       and every pinged address belongs to the inventory.
"""
from __future__ import annotations

import ipaddress
import json
import re

# Pinged on purpose though not in the inventory.
EXTERNAL_ICMP = {"1.1.1.1": "internet reachability (Cloudflare DNS)"}

_SELECTOR = re.compile(r"\{([^{}]*)\}")
_MATCHER = re.compile(r'(\w+)\s*(=~|!~|!=|=)\s*"((?:[^"\\]|\\.)*)"')


def scrape_instances(prom: dict) -> dict[str, set[str]]:
    """job -> the `instance` values its static targets produce.

    Plain jobs label each series with the target address; the blackbox jobs
    relabel instance from __param_target, which is that same string, so in
    both cases instance == the target as written.
    """
    out: dict[str, set[str]] = {}
    for job in prom.get("scrape_configs", []):
        insts = out.setdefault(job["job_name"], set())
        for sc in job.get("static_configs", []) or []:
            insts.update(sc.get("targets", []))
    return out


def _exprs(dashboard: dict):
    def walk(panels):
        for p in panels or []:
            for t in p.get("targets", []) or []:
                if t.get("expr"):
                    yield p.get("title", "?"), t["expr"]
            yield from walk(p.get("panels"))
    yield from walk(dashboard.get("panels"))


def selector_violations(dashboards: dict[str, str], prom: dict) -> list[str]:
    """dashboards: file name -> JSON text."""
    jobs = scrape_instances(prom)
    every = set().union(*jobs.values()) if jobs else set()
    out = []
    for name, text in sorted(dashboards.items()):
        for title, expr in _exprs(json.loads(text)):
            for body in _SELECTOR.findall(expr):
                m = {k: (op, v) for k, op, v in _MATCHER.findall(body)}
                job = m.get("job")
                inst = m.get("instance")
                if job and job[0] == "=" and "$" not in job[1]:
                    if job[1] not in jobs:
                        out.append(f"{name} [{title}]: job=\"{job[1]}\" is not scraped")
                        continue
                    pool = jobs[job[1]]
                else:
                    pool = every
                if not inst or "$" in inst[1]:
                    continue
                op, val = inst
                if op == "=" and val not in pool:
                    out.append(f"{name} [{title}]: instance=\"{val}\" is not a target"
                               + (f" of job {job[1]}" if job else ""))
                elif op == "=~" and not any(re.fullmatch(val, i) for i in pool):
                    out.append(f"{name} [{title}]: instance=~\"{val}\" matches no target")
    return sorted(set(out))


def _is_ip(v) -> bool:
    try:
        ipaddress.IPv4Address(str(v))
        return True
    except ValueError:
        return False


def icmp_violations(inventory: dict, network: dict, prom: dict) -> list[str]:
    targets = set(scrape_instances(prom).get("blackbox-icmp", set()))
    expected: dict[str, str] = {}
    exempt: dict[str, str] = {}
    out = []

    def consider(name, ip, mon):
        if not _is_ip(ip):
            return  # DHCP: no stable address to ping
        mon = mon or {}
        if mon.get("icmp") is False:
            if not str(mon.get("reason", "")).strip():
                out.append(f"{name}: monitoring.icmp false needs a reason")
            exempt[str(ip)] = name
        else:
            expected[str(ip)] = name

    for h in inventory.get("physical_hosts", []) or []:
        consider(h["name"], h.get("ip"), h.get("monitoring"))
    for kind in ("lxc", "vm"):
        for g in (inventory.get("guests", {}) or {}).get(kind, []) or []:
            if g.get("onboot") == 1 and g.get("state") == "running":
                consider(f"{kind} {g['id']} {g['name']}", g.get("ip"), g.get("monitoring"))
    vip = (network.get("vip") or {}).get("address")
    if vip:
        expected[str(vip)] = "Caddy VIP"

    for ip, name in sorted(expected.items()):
        if ip not in targets:
            out.append(f"{name} ({ip}) is not pinged by blackbox-icmp")
    for ip, name in sorted(exempt.items()):
        if ip in targets:
            out.append(f"{name} ({ip}) is pinged but the inventory exempts it")
    for ip in sorted(targets - set(expected) - set(exempt) - set(EXTERNAL_ICMP)):
        out.append(f"blackbox-icmp target {ip} is not in the inventory (retired?)")
    return out


_FILTER = re.compile(r"(==|!=|>=|<=|>|<)(?!\s*bool)\s*[-\d.\w(]")


def alert_rule_violations(rules: dict) -> list[str]:
    """A query that filters (`x == 0`, `age > N`) returns no data when all is
    well; with noDataState Alerting that healthy state fires. Missing series
    need their own absent() rule instead."""
    out = []
    for g in rules.get("groups", []):
        for r in g.get("rules", []):
            a = next((q for q in r.get("data", []) if q.get("refId") == "A"), None)
            expr = ((a or {}).get("model") or {}).get("expr", "")
            if r.get("noDataState") == "Alerting" and _FILTER.search(expr):
                out.append(f"alert {r['uid']}: filter query with noDataState Alerting "
                           "fires when healthy (use OK, and absent() for missing series)")
    return out


CONDITION_EXPR = "is_number($A) || is_nan($A) || is_inf($A)"


def rule_shape_violations(rules: dict) -> list[str]:
    """Every rule: A an instant Prometheus query, condition B the math
    expression that is 1 for each series A returns. A range query leaves the
    rule in Error; a threshold on the filtered value misses `x == 0`."""
    out = []
    for g in rules.get("groups", []):
        for r in g.get("rules", []):
            uid = r.get("uid")
            data = {q.get("refId"): q for q in r.get("data", [])}
            a = (data.get("A") or {}).get("model") or {}
            b = (data.get("B") or {}).get("model") or {}
            if r.get("condition") != "B" or set(data) != {"A", "B"}:
                out.append(f"alert {uid}: expected queries A and B with condition B")
                continue
            if a.get("instant") is not True or a.get("range") is not False:
                out.append(f"alert {uid}: query A must be instant: true, range: false "
                           "(a range query leaves the rule in Error)")
            if b.get("type") != "math" or b.get("expression") != CONDITION_EXPR:
                out.append(f"alert {uid}: condition B must be math `{CONDITION_EXPR}` "
                           "(fires for every series A returns)")
    return out


def disk_rule_violations(inventory: dict, rules: dict) -> list[str]:
    """homelab-disk-missing must list exactly the inventory's disks (by
    serial, on that host's node-exporter), boot disk included."""
    expected = set()
    for h in inventory.get("physical_hosts", []) or []:
        for d in h.get("disks", []) or []:
            expected.add((f"{h['ip']}:9100", str(d["serial"])))
    rule = next((r for g in rules.get("groups", []) for r in g.get("rules", [])
                 if r.get("uid") == "homelab-disk-missing"), None)
    if rule is None:
        return ["alert homelab-disk-missing is missing"] if expected else []
    expr = rule["data"][0]["model"]["expr"]
    listed = set(re.findall(r'absent\(smartmon_device_info\{instance="([^"]+)", serial_number="([^"]+)"\}\)', expr))
    out = [f"alert homelab-disk-missing does not watch {s} on {i} (inventory disks:)"
           for i, s in sorted(expected - listed)]
    out += [f"alert homelab-disk-missing watches {s} on {i}, not in the inventory"
            for i, s in sorted(listed - expected)]
    return out
