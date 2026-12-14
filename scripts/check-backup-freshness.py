#!/usr/bin/env python3
"""Check that every guest covered by a Proxmox backup job has a recent backup.

Independent of the Prometheus/Grafana path: asks the cluster directly, over
SSH to one node, which guests the enabled vzdump jobs cover and how old each
guest's newest archive is on any backup storage.

Exit status: 0 = all fresh, 1 = at least one guest stale or missing,
2 = could not query the cluster.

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


def expected_vmids(args, guests):
    """VMIDs covered by enabled backup jobs (or every guest for 'all' jobs)."""
    ids = set()
    for job in pvesh(args, "/cluster/backup"):
        if not int(job.get("enabled", 1)):
            continue
        if int(job.get("all", 0)):
            excluded = {int(v) for v in str(job.get("exclude", "")).split(",") if v}
            ids |= {g for g in guests if g not in excluded}
        else:
            ids |= {int(v) for v in str(job.get("vmid", "")).split(",") if v}
    return ids


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--ssh", default="pve-core", help="SSH target of any cluster node")
    p.add_argument("--ssh-opt", action="append", default=[], help="extra ssh option (repeatable)")
    p.add_argument("--max-age-hours", type=float, default=28.0)
    p.add_argument("--vmid", type=int, action="append", help="only check these VMIDs")
    p.add_argument("--json", action="store_true", help="machine-readable output")
    args = p.parse_args()

    try:
        resources = pvesh(args, "/cluster/resources", "--type", "vm")
        guests = {int(r["vmid"]): r for r in resources if "vmid" in r}
        wanted = set(args.vmid) if args.vmid else expected_vmids(args, guests)
        node = next(r["node"] for r in resources)
        storages = [s for s in pvesh(args, f"/nodes/{node}/storage", "--content", "backup")
                    if s.get("active", 1)]
        newest = {}
        for s in storages:
            for item in pvesh(args, f"/nodes/{node}/storage/{s['storage']}/content",
                              "--content", "backup"):
                vmid = int(item.get("vmid", 0))
                if item.get("ctime", 0) > newest.get(vmid, {}).get("ctime", 0):
                    newest[vmid] = {"ctime": item["ctime"], "volid": item["volid"]}
    except Exception as exc:  # noqa: BLE001 - report any query failure
        print(f"backup freshness: cannot query cluster: {exc}", file=sys.stderr)
        return 2

    now = time.time()
    limit = args.max_age_hours * 3600
    rows = []
    for vmid in sorted(wanted):
        g = guests.get(vmid, {})
        b = newest.get(vmid)
        age = (now - b["ctime"]) if b else None
        rows.append({
            "vmid": vmid,
            "name": g.get("name", "?"),
            "node": g.get("node", "?"),
            "status": g.get("status", "missing"),
            "age_hours": round(age / 3600, 1) if age is not None else None,
            "ok": age is not None and age <= limit,
            "volid": b["volid"] if b else None,
        })

    stale = [r for r in rows if not r["ok"]]
    if args.json:
        print(json.dumps({"max_age_hours": args.max_age_hours, "stale": len(stale), "guests": rows}, indent=2))
    else:
        for r in rows:
            age = "never" if r["age_hours"] is None else f"{r['age_hours']}h"
            print(f"{'OK   ' if r['ok'] else 'STALE'} {r['vmid']:>5} {r['name']:<14} {r['node']:<9} {r['status']:<8} {age}")
        print(f"{len(rows) - len(stale)}/{len(rows)} guests backed up within {args.max_age_hours:g}h")
    return 1 if stale else 0


if __name__ == "__main__":
    sys.exit(main())
