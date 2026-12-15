#!/usr/bin/env python3
"""One-time migration of the old flat syslog tree into hosts/ services/ other/.

The old receiver wrote <logs>/rsyslog/<sender hostname>/<program>.log[.N[.gz]].
The new one (iac/ansible/roles/rsyslog_receiver) files by what you search for when
something fails. This moves the old files with the same rules, as renames on the
same NFS export (no data is copied). Delete this script after the migration; it
stays in git history.

  migrate_logs_layout.py --print-rules          (on burndev: rules from the repo)
  migrate_logs_layout.py plan  --logs ROOT --rules-b64 B64
  migrate_logs_layout.py apply --logs ROOT --rules-b64 B64
  migrate_logs_layout.py undo  --logs ROOT --rules-b64 B64

Run plan/apply/undo INSIDE CT 115 as root: the old directories belong to uid 100000,
which is root there. From burndev, with nothing copied into the guest:

  RULES=$(python3 scripts/migrate_logs_layout.py --print-rules | base64 -w0)
  ssh pve-core "pct exec 115 -- python3 - plan --logs /mnt/synology/homelab/logs \\
      --rules-b64 $RULES" < scripts/migrate_logs_layout.py

plan   builds the whole old -> new manifest, validates it and prints a report. Changes nothing.
apply  does plan's checks again, then moves each file and verifies it (destination present,
       source gone, size and mtime unchanged). A destination that exists is never replaced:
       a source that would collide is filed as <name>.pre-split.<olddir>_<oldfile>, which
       logrotate's globs do not match, so it is kept, not rotated away. Re-running is safe:
       finished entries are in the manifest and no longer in the old tree.
undo   moves manifest entries back, only while the migrated file is still unchanged
       (same size and mtime). Rotating or compressing it counts as changed.

Exit: 0 ok, 1 validation or verification failed, 2 usage error.
"""
import argparse
import base64
import errno
import json
import os
import re
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path

OLD_DIR = "rsyslog"
MANIFEST = "other/.migration-manifest.jsonl"
SENTINEL = ".nas-sentinel"
# The same name rule as the receiver's ruleset: the first run of safe characters.
SAFE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")
FILE = re.compile(r"^(?P<prog>.*?)\.log(?P<rot>\.[0-9]+(?:\.gz)?)?$")
ADDON = re.compile(r"^app_[0-9a-z]+_([A-Za-z0-9][A-Za-z0-9._+-]*)")


def die(msg, code=1):
    print(f"migrate_logs_layout: {msg}", file=sys.stderr)
    sys.exit(code)


def print_rules():
    """Rules for the migration, from the repo (needs PyYAML; run on burndev)."""
    import yaml

    repo = Path(__file__).resolve().parent.parent
    inv = yaml.safe_load((repo / "inventory/hosts.yml").read_text())
    role = yaml.safe_load((repo / "iac/ansible/roles/rsyslog_receiver/defaults/main.yml").read_text())
    named = [h["name"] for h in inv["physical_hosts"]]
    named += [g["name"] for kind in ("lxc", "vm") for g in inv["guests"][kind]]
    # A name used twice (the two caddy guests) cannot be told apart from a hostname.
    senders = sorted(n for n in set(named) if named.count(n) == 1)
    nas = next(h["ip"] for h in inv["physical_hosts"] if h["name"] == "synology")
    return {
        "senders": senders,
        "services": role["rsyslog_receiver_services"],
        "noise": role["rsyslog_receiver_noise"],
        "nas_source_prefix": f"{nas}:",
    }


def program_name(raw):
    """The program a file name stands for, as the receiver's ruleset would name it."""
    m = SAFE.search(raw)
    prog = m.group(0) if m else "unknown-program"
    if prog.startswith("ansible-"):
        return "ansible", False
    if prog.startswith("app_"):
        m = ADDON.match(prog)
        return (m.group(1) if m else prog), True
    return prog, prog.startswith("hassio_")


def destination(rules, rel_dir, name):
    """New relative path for old file <rel_dir>/<name>, or None if it is not a log."""
    m = FILE.match(name)
    if not m:
        return None
    prog, addon_or_hassio = program_name(m.group("prog"))
    rot = m.group("rot") or ""
    top = rel_dir.split("/")
    legacy = top[0] == "legacy"
    host = top[-1]
    if len(top) > (2 if legacy else 1):
        return None
    # Old directories were named by the sender's own hostname: compare case-blind and
    # without the .lan domain. A name that is not an inventory host stays unknown.
    key = host.lower().removesuffix(".lan")
    sender = None if legacy else next((s for s in rules["senders"] if s.lower() == key), None)
    if sender is None:
        safe = SAFE.search(("legacy-" if legacy else "") + host)
        return f"other/unknown-{safe.group(0) if safe else 'noname'}/{prog}.log{rot}"
    if prog in rules["noise"]:
        return f"other/{sender}/{prog}.log{rot}"
    if addon_or_hassio or prog in rules["services"]:
        return f"services/{prog}/{sender}.log{rot}"
    return f"hosts/{sender}/{prog}.log{rot}"


def build(root, rules):
    """(entries, unmapped): every old file with its validated, unique destination."""
    old = root / OLD_DIR
    sources = []
    unmapped = []
    for dirpath, _dirs, files in os.walk(old):
        rel_dir = os.path.relpath(dirpath, old)
        for name in sorted(files):
            p = Path(dirpath) / name
            if rel_dir == "." or p.is_symlink() or not p.is_file():
                unmapped.append(str(p.relative_to(root)))
                continue
            dst = destination(rules, rel_dir, name)
            if dst is None:
                unmapped.append(str(p.relative_to(root)))
                continue
            st = p.stat()
            sources.append({"src": str(p.relative_to(root)), "dst": dst, "size": st.st_size, "mtime_ns": st.st_mtime_ns})
    by_dst = defaultdict(list)
    for e in sources:
        by_dst[e["dst"]].append(e)
    for dst, group in by_dst.items():
        if len(group) > 1 or (root / dst).exists():
            for e in group:
                tag = re.sub(r"[^A-Za-z0-9._+-]", "_", e["src"][len(OLD_DIR) + 1:])
                e["dst"] = f"{dst}.pre-split.{tag}"
                e["collision"] = True
    seen = {}
    for e in sources:
        if e["dst"] in seen:
            die(f"two sources map to {e['dst']}: {seen[e['dst']]} and {e['src']}")
        seen[e["dst"]] = e["src"]
        if (root / e["dst"]).exists():
            die(f"destination exists: {e['dst']}")
    return sources, sorted(unmapped)


def report(entries, unmapped):
    per = defaultdict(lambda: [0, 0])
    for e in entries:
        per[e["dst"].split("/")[0]][0] += 1
        per[e["dst"].split("/")[0]][1] += e["size"]
    print(f"{len(entries)} files, {sum(e['size'] for e in entries)} bytes to move")
    for cls in sorted(per):
        print(f"  {cls:9s} {per[cls][0]:6d} files {per[cls][1]:>14d} bytes")
    unknown = sorted({e["dst"].split("/")[1] for e in entries if e["dst"].startswith("other/unknown-")})
    if unknown:
        print("unresolved senders (filed under other/, not guessed): " + ", ".join(unknown))
    coll = [e for e in entries if e.get("collision")]
    if coll:
        print(f"{len(coll)} files collide and are filed as <name>.pre-split.<olddir>_<oldfile>; "
              "logrotate does not match them, so they are kept until you delete them")
    rotated = sum(1 for e in entries if re.search(r"\.log\.[0-9]+(\.gz)?$", e["dst"]))
    pre = sum(e["size"] for e in entries if ".pre-split." in e["dst"])
    print(f"{rotated} rotated files (.log.N[.gz]) sit in logrotate's numbered chain and may be shifted or deleted "
          f"once rotation is enabled; {pre} bytes are .pre-split files that are kept until you delete them. "
          "Old live files for programs that are still active become .pre-split; the rest become plain .log "
          "files that rotate once. Expect most history to stay until deleted by hand; do not rely on 30 days.")
    if unmapped:
        print(f"{len(unmapped)} files are not logs of the old layout and are left alone:")
        for u in unmapped[:20]:
            print(f"  {u}")


def check_mount(root, rules, skip, need_sentinel):
    if not (root / SENTINEL).is_file():
        if need_sentinel:
            die(f"{root / SENTINEL} is missing: this is not the prepared NAS log path")
        print(f"note: {root / SENTINEL} is missing; apply and undo will refuse until it exists")
    if skip:
        return
    out = subprocess.run(["findmnt", "-no", "FSTYPE,SOURCE", "-T", str(root)], capture_output=True, text=True)
    # An automount shows two lines (autofs, then the NFS mount); either guest or host is fine.
    mounts = [line.split(None, 1) for line in out.stdout.splitlines() if line.strip()]
    if out.returncode != 0 or not any(
        len(m) == 2 and m[0].startswith("nfs") and m[1].startswith(rules["nas_source_prefix"]) for m in mounts
    ):
        die(f"{root} is not on the NAS export ({rules['nas_source_prefix']}...): got '{' | '.join(out.stdout.split(chr(10)))}'")


def load_manifest(root):
    p = root / MANIFEST
    return [json.loads(line) for line in p.read_text().splitlines() if line] if p.exists() else []


def append_manifest(root, entry):
    """One line per finished move, flushed to disk before the next move."""
    p = root / MANIFEST
    p.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    with open(p, "a") as f:
        f.write(json.dumps(entry) + "\n")
        f.flush()
        os.fsync(f.fileno())


def write_manifest(root, entries):
    p = root / MANIFEST
    p.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    tmp = p.with_name(p.name + ".tmp")
    tmp.write_text("".join(json.dumps(e) + "\n" for e in entries))
    os.replace(tmp, p)


def move(root, src, dst, size, mtime_ns, record=None):
    """Link then unlink: never replaces an existing destination. Verified.

    record() runs right after the link, before the unlink, so a crash or a failed
    check can never leave a moved file out of the manifest. Both names pointing at
    one inode (a crash between link and unlink) is finished, not treated as a collision.
    """
    s, d = root / src, root / dst
    if not s.is_file():
        return f"cannot move {src} -> {dst}: source missing"
    if d.exists():
        if not os.path.samefile(s, d):
            return f"cannot move {src} -> {dst}: destination exists"
    else:
        d.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        try:
            os.link(s, d)
        except OSError as e:
            return f"cannot link {src} -> {dst}: {errno.errorcode.get(e.errno, e.errno)}"
    if record:
        record()
    try:
        os.unlink(s)
    except OSError as e:
        return f"linked but could not remove {src}: {errno.errorcode.get(e.errno, e.errno)}; both names exist"
    st = d.stat()
    if s.exists() or st.st_size != size or st.st_mtime_ns != mtime_ns:
        return f"verification failed for {dst}"
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("action", nargs="?", choices=["plan", "apply", "undo"])
    ap.add_argument("--print-rules", action="store_true")
    ap.add_argument("--logs")
    ap.add_argument("--rules-b64")
    ap.add_argument("--no-mount-check", action="store_true", help="tests only")
    a = ap.parse_args()
    if a.print_rules:
        print(json.dumps(print_rules()))
        return
    if not a.action or not a.logs:
        die("usage: <plan|apply|undo> --logs ROOT [--rules-b64 B64]", 2)
    root = Path(a.logs)
    if not a.rules_b64:
        die("--rules-b64 is required (see --print-rules)", 2)
    rules = json.loads(base64.b64decode(a.rules_b64))
    check_mount(root, rules, a.no_mount_check, a.action != "plan")

    if a.action == "undo":
        manifest = load_manifest(root)
        left, failed = [], 0
        todo = list(manifest)
        for e in manifest:
            s, d = root / e["src"], root / e["dst"]
            ok = d.is_file() and not s.exists() and d.stat().st_size == e["size"] and d.stat().st_mtime_ns == e["mtime_ns"]
            if not ok:
                print(f"left alone (changed, missing or source back): {e['dst']}")
                left.append(e)
                failed += 1
                continue
            err = move(root, e["dst"], e["src"], e["size"], e["mtime_ns"])
            if err:
                print(err)
                left.append(e)
                failed += 1
            else:
                todo.remove(e)
                write_manifest(root, todo)
        write_manifest(root, left)
        print(f"undone: {len(manifest) - len(left)}, left: {len(left)}")
        sys.exit(1 if failed else 0)

    entries, unmapped = build(root, rules)
    report(entries, unmapped)
    if a.action == "plan":
        print("plan only: nothing was moved")
        return
    errors = 0
    for e in entries:
        rec = {k: e[k] for k in ("src", "dst", "size", "mtime_ns")}
        err = move(root, e["src"], e["dst"], e["size"], e["mtime_ns"], lambda rec=rec: append_manifest(root, rec))
        if err:
            print(err)
            errors += 1
    print(f"moved {len(entries) - errors} of {len(entries)} files; manifest {root / MANIFEST} "
          f"({time.strftime('%F %T')})")
    sys.exit(1 if errors else 0)


if __name__ == "__main__":
    main()
