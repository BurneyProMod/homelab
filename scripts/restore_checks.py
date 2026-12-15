#!/usr/bin/env python3
"""What makes a copy in a recovery point good, for restore-app-data.sh.

  verify POINT_DIR
      Check every target where it lies; nothing is written.
  owners DIR
      Check that DIR/.owners is well formed and names only paths inside DIR.
  drill SNAP_ROOT POINT TARGET WORK STATUS_FILE
      Copy one target ("" = this month's in rotation) into WORK, apply the
      recorded owners there (as root), run the same checks on the copy and
      record the result in STATUS_FILE.

Exit 0 good, 1 problems found, 2 usage.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time


def check_dump(name, directory):
    """The newest dump starts and ends like a complete pg_dump file."""
    dumps = sorted(f for f in os.listdir(directory) if f.endswith(".sql") and not f.startswith("all_"))
    if not dumps:
        return [], [f"{name}: no dump"]
    path = os.path.join(directory, dumps[-1])
    with open(path, "rb") as f:
        head = f.read(200)
        f.seek(max(0, os.path.getsize(path) - 4096))
        tail = f.read()
    if not head.startswith(b"--") or b"PostgreSQL database" not in head:
        return [], [f"{name}: {dumps[-1]} does not start like a pg_dump file"]
    if b"dump complete" not in tail:
        return [], [f"{name}: {dumps[-1]} has no completion marker"]
    return [f"{dumps[-1]}: complete pg_dump file, {os.path.getsize(path)} bytes (not loaded)"], []


def check_sqlite(path):
    """"ok" or what is wrong. Read-only and immutable: writes nothing beside it."""
    try:
        con = sqlite3.connect(f"file:{path}?mode=ro&immutable=1", uri=True)
        result = con.execute("PRAGMA integrity_check").fetchone()[0]
        con.close()
        return result
    except sqlite3.Error as exc:
        return str(exc)


def data_dirs(name, directory):
    """Directories that must carry an .owners manifest: <slug>/ and
    volumes/<name>/ (sqlite_* snapshots have none); for k3s the target itself."""
    if name.startswith("k3s:"):
        return [directory]
    dirs = [os.path.join(directory, s) for s in os.listdir(directory)
            if os.path.isdir(os.path.join(directory, s)) and s != "volumes" and not s.startswith("sqlite_")]
    volumes = os.path.join(directory, "volumes")
    if os.path.isdir(volumes):
        dirs += [os.path.join(volumes, v) for v in os.listdir(volumes)]
    return dirs


def plain_relative(rel):
    """A relative path with no empty, "." or ".." component."""
    return all(p not in ("", ".", "..") for p in rel.split("/"))


def read_owners(directory):
    """(rows, "") from directory/.owners, or ([], why it cannot be used).

    Ownership is applied to these paths as root, so every row is checked before
    any is used: each must stay inside the directory, also through symlinks
    (the last component may be one: it is never followed)."""
    if os.path.islink(directory):
        return [], "is a symlink"
    manifest = os.path.join(directory, ".owners")
    if not os.path.isfile(manifest):
        return [], "has no .owners manifest"
    base = os.path.realpath(directory)
    rows = []
    with open(manifest, newline="\n", errors="surrogateescape") as f:
        for number, line in enumerate(f, 1):
            fields = line.rstrip("\n").split("|", 3)
            if len(fields) != 4 or not (fields[0].isdecimal() and fields[1].isdecimal()):
                return [], f".owners line {number} is malformed"
            uid, gid, _, rel = fields
            if rel and not (plain_relative(rel) and os.path.realpath(os.path.dirname(os.path.join(directory, rel)))
                            == os.path.normpath(os.path.join(base, os.path.dirname(rel)))):
                return [], f".owners line {number} names a path outside the directory"
            rows.append((int(uid), int(gid), rel))
    return (rows, "") if rows else ([], ".owners is empty")


def check_owners(name, directory, label, restored):
    """Every path .owners lists is there. On a restored copy also give each its
    owner (possible only as root) and check that it has it."""
    rows, unusable = read_owners(directory)
    if unusable:
        return [], [f"{name}: {label} {unusable}"]
    missing = wrong = 0
    for uid, gid, rel in rows:
        path = os.path.join(directory, rel) if rel else directory
        if not os.path.lexists(path):
            missing += 1
        elif restored:
            if os.geteuid() == 0:
                os.lchown(path, uid, gid)
            st = os.lstat(path)
            wrong += (st.st_uid, st.st_gid) != (uid, gid)
    problems = []
    if missing:
        problems.append(f"{name}: {label}: {missing} of {len(rows)} path(s) in .owners are absent")
    if wrong:
        problems.append(f"{name}: {label}: {wrong} path(s) without their owner"
                        + ("" if os.geteuid() == 0 else " (not run as root, so ownership was not applied)"))
    verdict = "restored with their owners" if restored else "present"
    return ([] if problems else [f"{label}: {len(rows)} path(s) {verdict}"]), problems


def absent_parts(name, directory, label, expected):
    """What the backup recorded as part of this copy and is not there."""
    out = []
    for part in expected:
        if part != "." and not (isinstance(part, str) and plain_relative(part)):
            out.append(f"{name}: SNAPSHOT.json records an unusable path")
            continue
        path = os.path.join(directory, part)
        # SQLite parts are sqlite_<slug>/<file>; a directory part is a bare name.
        is_file = part.startswith("sqlite_") and "/" in part
        there = os.path.isfile(path) if is_file else os.path.isdir(path)
        if not there:
            out.append(f"{name}: {label}/{part} is recorded in SNAPSHOT.json and absent")
    return out


def check_target(name, directory, label, expected=None, restored=False):
    """(number of things checked, passed, problems) for one target's copy.
    expected is the copy's "parts" in SNAPSHOT.json; points made before those
    were recorded have none, and only what is there can be checked."""
    if name.startswith("postgres:"):
        passed, problems = check_dump(name, directory)
        return 1, passed, problems
    count, passed, problems = 0, [], absent_parts(name, directory, label, expected or [])
    for snap in sorted(s for s in os.listdir(directory) if s.startswith("sqlite_")):
        for f in sorted(os.listdir(os.path.join(directory, snap))):
            count += 1
            result = check_sqlite(os.path.join(directory, snap, f))
            if result == "ok":
                passed.append(f"{label}/{snap}/{f}: integrity_check ok")
            else:
                problems.append(f"{name}: {label}/{snap}/{f}: integrity_check: {result}")
    for sub in data_dirs(name, directory):
        rel = os.path.relpath(sub, directory)
        # Not through a symlink on the way (volumes/): owners are applied there.
        if os.path.realpath(sub) != os.path.normpath(os.path.join(os.path.realpath(directory), rel)):
            count += 1
            problems.append(f"{name}: {label}/{rel} is reached through a symlink")
            continue
        ok, bad = check_owners(name, sub, label if rel == "." else f"{label}/{rel}", restored)
        count += 1
        passed += ok
        problems += bad
    if not count and not problems:
        problems.append(f"{name}: nothing restorable was found (no .owners, no SQLite snapshot)")
    return count, passed, problems


def verify(root):
    with open(os.path.join(root, "SNAPSHOT.json")) as f:
        meta = json.load(f)
    problems, checked, unrecorded = [], 0, 0
    for name, t in sorted(meta["targets"].items()):
        directory = os.path.join(root, t["dir"])
        if t["copy"] == "missing":
            problems.append(f"{name}: no good copy in this point")
        elif not os.path.isdir(directory):
            problems.append(f"{name}: {t['dir']} is absent")
        else:
            unrecorded += "parts" not in t and not name.startswith("postgres:")
            count, _, bad = check_target(name, directory, t["dir"], t.get("parts"))
            checked += count
            problems += bad
    for p in problems:
        print(f"PROBLEM {p}")
    if unrecorded:
        print(f"NOTE {unrecorded} target(s) record no expected contents (an older point): "
              "something missing as a whole cannot be detected")
    print(f"{os.path.basename(root)}: {checked} checked, {len(problems)} problem(s)")
    return 1 if problems else 0


def record(status_path, ok, fields):
    """Replace the drill status; last_success only moves on a pass."""
    try:
        with open(status_path) as f:
            prev = json.load(f)
    except (OSError, ValueError):
        prev = {}
    now = int(time.time())
    out = {"last_attempt": now, "last_success": now if ok else int(prev.get("last_success") or 0),
           "success": ok, **fields,
           "scope": "one sampled target restored to isolated scratch space; "
                    "other targets and points are not verified by this run"}
    tmp = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(status_path), delete=False)
    json.dump(out, tmp, indent=1)
    tmp.close()
    os.chmod(tmp.name, 0o644)
    os.replace(tmp.name, status_path)


def restore_copy(name, src, work):
    """Copy one target into scratch space; a list of problems, empty when done.
    Of a Postgres target only the newest dump is copied: it is what is checked."""
    only = []
    files = [os.path.join(r, f) for r, _, fs in os.walk(src) for f in fs]
    if name.startswith("postgres:"):
        dumps = sorted(f for f in os.listdir(src) if f.endswith(".sql") and not f.startswith("all_"))
        files = [os.path.join(src, f) for f in dumps[-1:]]
        only = [f"--include=/{f}" for f in dumps[-1:]] + ["--exclude=*"]
    need = sum(os.lstat(f).st_size for f in files)
    free = shutil.disk_usage(work).free
    if need * 1.1 + 64 * 2**20 > free:
        return [f"{name}: needs {need // 2**20} MiB, only {free // 2**20} MiB free under {work}"]
    r = subprocess.run(["rsync", "-aHAX", "--exclude=/.last-success", *only, src + "/", work + "/"],
                       capture_output=True, text=True)
    return [f"{name}: copy failed: {r.stderr.strip()[:200]}"] if r.returncode else []


def drill(snap_root, point, wanted, work, status_path):
    with open(os.path.join(snap_root, point, "SNAPSHOT.json")) as f:
        targets = json.load(f)["targets"]
    eligible = sorted(n for n, t in targets.items() if t["copy"] != "missing")
    if wanted and wanted not in targets:
        print(f"restore-app-data: {wanted} is not in recovery point {point}", file=sys.stderr)
        return 2
    target, passed, problems = wanted, [], []
    if not wanted:
        if eligible:
            tm = time.gmtime()
            target = eligible[(tm.tm_year * 12 + tm.tm_mon) % len(eligible)]  # monthly rotation
        else:
            problems.append("no target with a good copy in this point")
    if target:
        t = targets[target]
        src = os.path.join(snap_root, point, t["dir"])
        print(f"drill: {target} from {point} (1 of {len(eligible)} targets with a copy) -> {work}")
        if t["copy"] == "missing" or not os.path.isdir(src):
            problems.append(f"{target}: no good copy in {point}")
        else:
            problems += restore_copy(target, src, work)
            if not problems:
                _, passed, problems = check_target(target, work, t["dir"], t.get("parts"), restored=True)
    for c in passed:
        print(f"  ok   {c}")
    for p in problems:
        print(f"  PROBLEM {p}")
    record(status_path, not problems, {"point": point, "target": target,
                                       "sampled_targets": 1 if target else 0,
                                       "eligible_targets": len(eligible),
                                       "checks": passed, "problems": problems})
    print(("DRILL OK " if not problems else "DRILL FAILED ") + f"{target} from {point}. "
          "This sampled one target; it does not verify the other targets or points.")
    return 1 if problems else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["verify"] and len(sys.argv) == 3:
        sys.exit(verify(sys.argv[2]))
    if sys.argv[1:2] == ["owners"] and len(sys.argv) == 3:
        unusable = read_owners(sys.argv[2])[1]
        sys.exit(f"restore-app-data: {sys.argv[2]} {unusable}" if unusable else 0)
    if sys.argv[1:2] == ["drill"] and len(sys.argv) == 7:
        sys.exit(drill(*sys.argv[2:]))
    sys.exit(__doc__)
