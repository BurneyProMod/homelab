#!/usr/bin/env python3
"""Check that guests have a fresh app-data recovery point before an update.

For each guest (by VMID) the app-data targets that hold its data are derived
from the inventory: guest:<label> and postgres:<label> for its backup label,
k3s:<name> for k3s nodes. Every such target must, in backup-status.json,
have result "ok" and a last_success within --max-age-hours, AND be a
"fresh" copy in the newest recovery point (snapshots/<point>/SNAPSHOT.json),
which itself must be within --max-age-hours. With --verify the newest point
is also checked by `restore-app-data.sh verify`.

Guests with no app-data targets pass (their protection is the vzdump image,
which check-backup-freshness.py covers).

Exit status: 0 = all fresh, 1 = at least one target not fresh,
2 = status or recovery point unreadable, or bad arguments.

Example (on burndev, where the NAS is /mnt/syn):
  scripts/check-app-data-freshness.py --vmid 114 --vmid 119 --verify
"""

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


def nas_root(backup_cfg):
    if os.environ.get("NAS_ROOT"):
        return Path(os.environ["NAS_ROOT"])
    for p in backup_cfg.get("nas", {}).get("mount_paths", {}).values():
        if Path(p, "backups/homelab").is_dir():
            return Path(p)
    raise RuntimeError("cannot find the NAS mount; set NAS_ROOT")


def targets_by_vmid(inv, backup_cfg):
    pg = {t["label"] for t in backup_cfg.get("pg_targets", [])}
    out = {}
    for kind in ("lxc", "vm"):
        for g in inv.get("guests", {}).get(kind, []):
            t = []
            label = (g.get("backup") or {}).get("label")
            if label:
                t.append(f"guest:{label}")
                if label in pg:
                    t.append(f"postgres:{label}")
            if g.get("role") == "k3s":
                t.append(f"k3s:{g['name']}")
            out[int(g["id"])] = (g.get("name", "?"), t)
    return out


def point_time(name):
    return dt.datetime.strptime(name[:17], "%Y-%m-%dT%H%M%S").timestamp()


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--vmid", type=int, action="append", required=True)
    p.add_argument("--max-age-hours", type=float, default=28.0)
    p.add_argument("--inventory", default=str(ROOT / "inventory/hosts.yml"))
    p.add_argument("--backup-config", default=str(ROOT / "inventory/backup.yml"))
    p.add_argument("--verify", action="store_true", help="also verify the newest recovery point")
    args = p.parse_args()

    try:
        inv = yaml.safe_load(Path(args.inventory).read_text())
        cfg = yaml.safe_load(Path(args.backup_config).read_text())
        nas = nas_root(cfg)
        status = json.loads((nas / "backups/homelab/backup-status.json").read_text())
        snaps = nas / "backups/homelab/snapshots"
        names = sorted(n for n in os.listdir(snaps)
                       if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{6}(-\d+)?", n))
        if not names:
            raise RuntimeError(f"no recovery points in {snaps}")
        point = names[-1]
        meta = json.loads((snaps / point / "SNAPSHOT.json").read_text())["targets"]
    except Exception as exc:  # noqa: BLE001 - any read failure blocks the update
        print(f"app-data freshness: cannot read backup state: {exc}", file=sys.stderr)
        return 2

    by_vmid = targets_by_vmid(inv, cfg)
    unknown = [v for v in args.vmid if v not in by_vmid]
    if unknown:
        print(f"app-data freshness: VMIDs not in the inventory: {unknown}", file=sys.stderr)
        return 2

    now, limit = time.time(), args.max_age_hours * 3600
    point_age = now - point_time(point)
    per_target = status.get("targets") or {}
    bad = 0
    print(f"newest recovery point: {point} ({point_age / 3600:.1f}h old)")
    if point_age > limit:
        print(f"STALE     recovery point {point} is older than {args.max_age_hours:g}h")
        bad += 1
    for vmid in sorted(args.vmid):
        name, targets = by_vmid[vmid]
        if not targets:
            print(f"OK        {vmid:>5} {name:<14} no app-data targets (vzdump only)")
            continue
        for t in targets:
            s = per_target.get(t)
            copy = meta.get(t, {}).get("copy", "absent")
            if s is None:
                state, why = "MISSING", "not in backup-status.json"
            elif s.get("result") != "ok":
                state, why = "FAILED", s.get("errors") or "last run failed"
            elif not s.get("last_success") or now - s["last_success"] > limit:
                state, why = "STALE", "last success too old"
            elif copy != "fresh":
                state, why = "NOT-IN-POINT", f"copy in {point} is {copy}"
            else:
                state, why = "OK", ""
            bad += state != "OK"
            print(f"{state:<9} {vmid:>5} {name:<14} {t}" + (f"  ({why})" if why else ""))

    if args.verify and not bad:
        env = dict(os.environ, NAS_ROOT=str(nas))
        r = subprocess.run(["bash", str(ROOT / "scripts/restore-app-data.sh"), "verify", point],
                           env=env, capture_output=True, text=True)
        print(r.stdout.strip())
        if r.returncode != 0:
            print(f"VERIFY    recovery point {point} failed verification", file=sys.stderr)
            return 1 if r.returncode == 1 else 2
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
