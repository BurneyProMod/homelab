"""Publish a recovery point from the runner's results and update backup-status.json.

Only successful targets come from current/. A failed copy may be partial, so
carry the last snapshot's files and expected parts, or record it as missing.
"""
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path


def read_json(path):
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, ValueError):
        return {}


def points(root):
    return sorted(p for p in root.iterdir()
                  if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{6}(-\d+)?", p.name)
                  and not p.is_symlink() and p.is_dir())


def prune(root, published):
    # Keep the latest copy on each of seven backup days and four ISO weeks.
    daily, weekly = {}, {}
    history = points(root)
    for point in history:
        day = dt.date.fromisoformat(point.name[:10])
        daily[day] = weekly[day.isocalendar()[:2]] = point
    keep = {published, *list(daily.values())[-7:], *list(weekly.values())[-4:]}
    for point in history:
        if point not in keep:
            print(f"  pruning recovery point {point.name}")
            shutil.rmtree(point)


def snapshot(current, root, targets):
    root.mkdir(exist_ok=True)
    for leftover in root.glob(".partial-*"):
        if leftover.is_dir() and not leftover.is_symlink():
            shutil.rmtree(leftover)
    history = points(root)
    previous = history[-1] if history else None
    old = read_json(previous / "SNAPSHOT.json").get("targets", {}) if previous else {}
    timestamp = dt.datetime.now().strftime("%Y-%m-%dT%H%M%S")
    final = root / timestamp
    n = 0
    while final.exists():
        n += 1
        final = root / f"{timestamp}-{n}"
    print(f"== recovery point {final.name} ==")
    manifest = {}
    stage = root / f".partial-{final.name}"
    stage.mkdir()
    try:
        for name, target in targets.items():
            folder = target["dir"]
            source = current / folder
            prior = previous / folder if previous else None
            link = [f"--link-dest={prior}"] if prior and prior.is_dir() else []
            if target["result"] == "ok":
                entry = {"copy": "fresh", "dir": folder, "parts": target["parts"]}
            elif link:
                source = prior
                entry = {"copy": "carried", "dir": folder, "from": previous.name}
                if "parts" in old.get(name, {}):
                    entry["parts"] = old[name]["parts"]
            else:
                print(f"  WARN: {name} has no good copy for this recovery point")
                manifest[name] = {"copy": "missing", "dir": folder}
                continue
            dest = stage / folder
            dest.mkdir(parents=True)
            subprocess.run(["rsync", "-aH", "--no-owner", "--no-group", *link,
                            f"{source}/", f"{dest}/"], check=True)
            manifest[name] = entry
        (stage / "SNAPSHOT.json").write_text(json.dumps(
            {"name": final.name, "targets": manifest}, indent=2))
        stage.rename(final)
    except Exception:
        shutil.rmtree(stage, ignore_errors=True)
        raise
    return final


def read_results(previous):
    targets = {}
    for line in sys.stdin:
        name, source, folder, start, end, artifact, errors, *parts = line.rstrip("\n").split("\t")
        if name in targets or not folder or Path(folder).is_absolute() or ".." in Path(folder).parts:
            raise ValueError(f"invalid backup target {name}: {folder}")
        last = previous.get(name, {}).get("last_success")
        targets[name] = {
            "result": "failed" if errors else "ok", "source": source,
            "started": int(start), "finished": int(end), "artifact": artifact,
            "errors": errors.rstrip("; "), "last_success": last if errors else int(end),
            "dir": folder, "parts": parts,
        }
    return targets


def main(current, expected, failures):
    root = current.parent / "snapshots"
    status = current.parent / "backup-status.json"
    previous = read_json(status)
    targets = read_results(previous.get("targets") or {})
    if not targets or len(targets) != expected:
        sys.exit(f"ERROR: received {len(targets)} of {expected} targets, keeping previous recovery points")
    point = None
    try:
        point = snapshot(current, root, targets)
        prune(root, point)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        failures += 1
        action = "pruning failed" if point else "could not be created"
        print(f"WARN: recovery point {action}: {exc}")

    now = int(time.time())
    failed = sorted(name for name, t in targets.items() if t["result"] == "failed")
    counts = Counter(name.split(":")[0] for name in targets)
    for target in targets.values():
        del target["dir"], target["parts"]
    report = {
        "last_attempt": now, "last_success": previous.get("last_success", 0) if failures else now,
        "success": int(not failures), "expected_targets": expected,
        "completed_targets": expected - len(failed), "failures": failures,
        "guests": counts["guest"], "standalone": counts["standalone"],
        "postgres": counts["postgres"], "k3s_nodes": counts["k3s"],
        "failed_targets": " ".join(failed), "targets": targets,
        "latest_snapshot": point.name if point else previous.get("latest_snapshot"),
        "snapshot_created": bool(point),
    }
    # Rename in place: the NAS may squash root and refuse an in-place edit.
    temp = status.with_suffix(f".json.tmp.{os.getpid()}")
    temp.write_text(json.dumps(report, indent=2) + "\n")
    temp.replace(status)
    outcome = f"FINISHED WITH {failures} FAILURES" if failures else "complete"
    print(f"App-data backup {outcome}: {expected - len(failed)}/{expected} targets copied")
    if failed:
        print("Failed targets:", *failed)
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])))
