#!/usr/bin/env python3
"""Check that every expected guest is covered by a Proxmox backup job and has a recent backup.

Independent of the Prometheus/Grafana path: asks the cluster directly, over
SSH to one node.

Expected guests come from inventory/hosts.yml (every guest unless it sets
`vzdump: false`), or from --vmid. Coverage is checked by VMID identity, not
by counts:
  - a guest no enabled job selects is UNCOVERED
  - a job pinned to a node (`node` set) only backs up guests currently on
    that node, so a guest that migrated away is UNCOVERED too
  - an empty selection (no enabled job, or no guest selected) is an error
Archives are looked up on every online node: shared storages once (archives
de-duplicated by volid), node-local storages such as `local` on each node.

Exit status: 0 = all covered and fresh, 1 = at least one guest uncovered,
stale or missing, 2 = could not query the cluster or the selection is empty
or unsupported.

Examples:
  scripts/check-backup-freshness.py                      # via the pve-core alias
  scripts/check-backup-freshness.py --vmid 118 --vmid 120
  scripts/check-backup-freshness.py --ssh ansible@192.168.1.30 \
      --ssh-opt=-i --ssh-opt=~/.ssh/id_ed25519_npburney_burndev
"""

import argparse
import json
import os
import shlex
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class SelectionError(Exception):
    """The backup job selection cannot be evaluated safely."""


def pvesh(args, path, *extra):
    cmd = ["pvesh", "get", path, "--output-format", "json", *extra]
    user = args.ssh.split("@", 1)[0] if "@" in args.ssh else None
    if user and user != "root":
        cmd = ["sudo", "-n", *cmd]
    ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
           *[os.path.expanduser(o) for o in args.ssh_opt], args.ssh,
           " ".join(shlex.quote(c) for c in cmd)]
    out = subprocess.run(ssh, capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)}: {out.stderr.strip() or out.returncode}")
    return json.loads(out.stdout)


def inventory_vmids(path):
    import yaml  # only needed when the inventory is used
    inv = yaml.safe_load(Path(path).read_text())
    ids = set()
    for kind in ("lxc", "vm"):
        for g in inv.get("guests", {}).get(kind, []):
            if g.get("vzdump", True) is not False:
                ids.add(int(g["id"]))
    return ids


def job_coverage(jobs, guests):
    """Map vmid -> job id for guests an enabled job will really back up.

    Also returns {vmid: reason} for guests a job names but will skip.
    """
    covered, skipped, enabled = {}, {}, 0
    for job in jobs:
        if not int(job.get("enabled", 1)):
            continue
        enabled += 1
        jid = job.get("id", "?")
        if job.get("pool"):
            raise SelectionError(f"job {jid} selects by pool; coverage cannot be verified")
        if int(job.get("all", 0)):
            excluded = {int(v) for v in str(job.get("exclude", "")).split(",") if v}
            selected = {g for g in guests if g not in excluded}
        else:
            selected = {int(v) for v in str(job.get("vmid", "")).split(",") if v}
        pinned = job.get("node")
        for vmid in selected:
            where = guests.get(vmid, {}).get("node")
            if pinned and where and where != pinned:
                skipped.setdefault(vmid, f"job {jid} runs on {pinned}, guest is on {where}")
                continue
            covered.setdefault(vmid, jid)
    if not enabled:
        raise SelectionError("no enabled backup job")
    if not covered:
        raise SelectionError("enabled backup jobs select no guests")
    return covered, skipped


def newest_archives(args):
    """vmid -> newest archive across every online node's backup storages."""
    nodes = [n["node"] for n in pvesh(args, "/nodes") if n.get("status") == "online"]
    offline = [n["node"] for n in pvesh(args, "/nodes") if n.get("status") != "online"]
    if not nodes:
        raise RuntimeError("no online node")
    seen_shared, seen_volids, newest = set(), set(), {}
    for node in nodes:
        for s in pvesh(args, f"/nodes/{node}/storage", "--content", "backup"):
            if not s.get("active", 1) or not s.get("enabled", 1):
                continue
            sid = s["storage"]
            if s.get("shared"):
                if sid in seen_shared:
                    continue
                seen_shared.add(sid)
            for item in pvesh(args, f"/nodes/{node}/storage/{sid}/content",
                              "--content", "backup"):
                key = item["volid"] if s.get("shared") else f"{node}:{item['volid']}"
                if key in seen_volids:
                    continue
                seen_volids.add(key)
                vmid = int(item.get("vmid", 0))
                if item.get("ctime", 0) > newest.get(vmid, {}).get("ctime", 0):
                    newest[vmid] = {"ctime": item["ctime"], "volid": key}
    return newest, offline


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--ssh", default="pve-core", help="SSH target of any cluster node")
    p.add_argument("--ssh-opt", action="append", default=[], help="extra ssh option (repeatable)")
    p.add_argument("--max-age-hours", type=float, default=28.0)
    p.add_argument("--vmid", type=int, action="append", help="only check these VMIDs")
    p.add_argument("--inventory", default=str(ROOT / "inventory/hosts.yml"),
                   help="expected guests (ignored with --vmid)")
    p.add_argument("--json", action="store_true", help="machine-readable output")
    args = p.parse_args()

    try:
        resources = pvesh(args, "/cluster/resources", "--type", "vm")
        guests = {int(r["vmid"]): r for r in resources if "vmid" in r}
        covered, skipped = job_coverage(pvesh(args, "/cluster/backup"), guests)
        wanted = set(args.vmid) if args.vmid else inventory_vmids(args.inventory)
        if not wanted:
            raise SelectionError("no expected guests")
        newest, offline = newest_archives(args)
    except SelectionError as exc:
        print(f"backup freshness: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:  # noqa: BLE001 - report any query failure
        print(f"backup freshness: cannot query cluster: {exc}", file=sys.stderr)
        return 2
    if offline:
        print(f"backup freshness: offline nodes not searched: {', '.join(offline)}", file=sys.stderr)

    now = time.time()
    limit = args.max_age_hours * 3600
    rows = []
    for vmid in sorted(wanted):
        g = guests.get(vmid, {})
        b = newest.get(vmid)
        age = (now - b["ctime"]) if b else None
        if vmid not in covered:
            state = "UNCOVERED"
            reason = skipped.get(vmid, "no enabled job selects it")
        elif b is None:
            state, reason = "MISSING", "no archive on any backup storage"
        elif age > limit:
            state, reason = "STALE", f"newest archive is {age / 3600:.1f}h old"
        else:
            state, reason = "OK", ""
        rows.append({
            "vmid": vmid,
            "name": g.get("name", "?"),
            "node": g.get("node", "?"),
            "status": g.get("status", "missing"),
            "job": covered.get(vmid),
            "state": state,
            "reason": reason,
            "age_hours": round(age / 3600, 1) if age is not None else None,
            "ok": state == "OK",
            "volid": b["volid"] if b else None,
        })
    extra = sorted(set(covered) - wanted) if not args.vmid else []

    bad = [r for r in rows if not r["ok"]]
    if args.json:
        print(json.dumps({"max_age_hours": args.max_age_hours, "stale": len(bad),
                          "not_in_inventory": extra, "guests": rows}, indent=2))
    else:
        for r in rows:
            age = "never" if r["age_hours"] is None else f"{r['age_hours']}h"
            print(f"{r['state']:<9} {r['vmid']:>5} {r['name']:<14} {r['node']:<9} {r['status']:<8} {age}"
                  + (f"  ({r['reason']})" if r["reason"] else ""))
        if extra:
            print(f"note: jobs also back up VMIDs not in the inventory: {', '.join(map(str, extra))}")
        print(f"{len(rows) - len(bad)}/{len(rows)} guests covered and backed up within {args.max_age_hours:g}h")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
