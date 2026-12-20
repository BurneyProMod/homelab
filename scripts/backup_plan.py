#!/usr/bin/env python3
"""The backup plan, read straight from the inventory, as tab-separated lines.

Replaces the generated config/hosts.yaml: backup-app-data.sh,
restore-app-data.sh and the runner deploy scripts ask this for exactly the
fields they use. Sources: inventory/hosts.yml (hosts, guests and their
`backup:` fields) and inventory/backup.yml (runner settings, Postgres
targets). HOMELAB_INVENTORY_DIR points elsewhere (tests).

Usage: backup_plan.py KIND
  guests      label  ip  type  jump  pause  sources   (running guests with backup:)
  standalone  label  ip  ssh_user  type  jump  sources  (physical hosts with backup:)
  postgres    label  ip  container  user  scope  database
  k3s         name   ip                            (running guests with role k3s)
  runner      vmid   node  ip  schedule            (the backup runner LXC)
  targets     KIND:LABEL, one per line, sorted
  run         all copy jobs, each prefixed by kind, from one inventory read
  check       validate only; prints a summary

Output contract, for `IFS=$'\\t' read -r ...` in bash: one line per entry,
fields separated by one tab, no field ever empty ("-" stands for none: jump,
pause, database), no tab or newline inside a field. Tab is a whitespace IFS
character, so bash would merge an empty field into its neighbour and shift
every field after it; that is why empty fields are never printed. Lists
(sources, pause) are one field, space-separated, so a path may not contain
whitespace. Pause is comma-separated.

Exit 0 with the lines, or exit 1 with the reason on stderr and nothing on
stdout: any problem in the inventory fails the whole plan, never one entry.
It plans; it does not copy, schedule or prune anything.
"""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.exit("backup plan: python3 PyYAML is required (Debian: apt install python3-yaml)")

ROOT = Path(__file__).resolve().parents[1]
LABEL_RE = re.compile(r"[a-z0-9][a-z0-9-]*")
SCHEDULE_RE = re.compile(r"[0-9*/,-]+( [0-9*/,-]+){4}")


class PlanError(Exception):
    pass


def slug(src: str) -> str:
    """Destination dir name for a source, exactly as backup-app-data.sh builds it."""
    if src.startswith("sqlite:"):
        return "sqlite_" + src[len("sqlite:"):].lstrip("/").replace("/", "_")
    return src.lstrip("/").replace("/", "_")


def check_destinations(rows: list[dict]) -> list[str]:
    """Problems that would make two sources share a backup path.

    rows: {"label", "type", "sources": [..]}. Validation only: an existing
    destination is never renamed or migrated.
    """
    problems, owner = [], {}
    for r in rows:
        label = r["label"]
        if not LABEL_RE.fullmatch(label):
            problems.append(f"backup label {label!r}: use lowercase letters, digits and '-'")
        if r["type"] not in ("docker", "native"):
            problems.append(f"backup label {label}: type must be docker or native")
        for src in r["sources"]:
            path = src[len("sqlite:"):] if src.startswith("sqlite:") else src
            if not path.startswith("/") or "/../" in path + "/" or "/./" in path + "/":
                problems.append(f"{label}: source {src!r} must be an absolute, normalised path")
            dest = f"{r['type']}/{label}/{slug(src)}"
            if dest in owner and owner[dest] != src:
                problems.append(f"{label}: {owner[dest]!r} and {src!r} both map to {dest}")
            owner.setdefault(dest, src)
            if slug(src) == "volumes" and r["type"] == "docker":
                problems.append(f"{label}: source {src!r} collides with the volumes/ directory")
    return problems


def field(value, what: str, empty: str | None = None) -> str:
    """One output field: text with no tab or newline, never empty."""
    s = "" if value is None else str(value)
    if s == "":
        if empty is None:
            raise PlanError(f"{what} is empty")
        return empty
    if "\t" in s or "\n" in s or "\r" in s:
        raise PlanError(f"{what} contains a tab or newline: {s!r}")
    return s


def word_list(values, what: str) -> list[str]:
    """A list printed as one space-separated field: no item may hold whitespace."""
    out = []
    for v in values or []:
        s = str(v)
        if not s or any(c.isspace() for c in s):
            raise PlanError(f"{what}: {s!r} is empty or contains whitespace")
        out.append(s)
    return out


def load(inventory_dir: Path) -> dict:
    """Every entry of the plan, validated as a whole."""
    try:
        hosts = yaml.safe_load((inventory_dir / "hosts.yml").read_text()) or {}
        cfg = yaml.safe_load((inventory_dir / "backup.yml").read_text()) or {}
    except (OSError, yaml.YAMLError) as exc:
        raise PlanError(f"cannot read the inventory: {exc}") from exc
    try:
        return _plan(hosts, cfg)
    except (KeyError, TypeError, AttributeError) as exc:
        raise PlanError(f"inventory is missing or has a malformed field: {exc!r}") from exc


def _plan(hosts: dict, cfg: dict) -> dict:
    labels: dict[str, str] = {}        # label -> address, for pg_targets
    guests, k3s, all_guests, dest_rows = [], [], [], []
    holds: dict[int, tuple[str, list[str]]] = {}   # VMID -> (name, targets with its data)

    for kind in ("lxc", "vm"):
        for g in hosts["guests"].get(kind) or []:
            all_guests.append(g)
            running = g["state"] == "running"
            b = g.get("backup") or {}
            holds[int(g["id"])] = (g.get("name", "?"), ([f"guest:{b['label']}"] if b.get("label") else [])
                                   + ([f"k3s:{g['name']}"] if g.get("role") == "k3s" else []))
            if g.get("role") == "k3s" and running:
                k3s.append([field(g["name"], f"guest {g['id']} name"),
                            field(g["ip"], f"guest {g['id']} ip")])
            if not b:
                continue
            ip = g.get("ip")
            if ip in (None, "", "dhcp"):
                raise PlanError(f"guest {g['id']} has backup fields but no static address")
            sources = word_list(b.get("sources"), f"guest {g['id']} backup.sources")
            if not sources:
                raise PlanError(f"guest {g['id']}: backup.sources is empty")
            # pause: sources whose stack is frozen (docker compose pause), not
            # stopped, for the copy: a restart would lose in-memory state
            # (OpenBao reseals on every start).
            pause = word_list(b.get("pause"), f"guest {g['id']} backup.pause")
            if pause and (b.get("type") != "docker" or not set(pause) <= set(sources)):
                raise PlanError(f"guest {g['id']}: backup.pause must list docker sources of the same guest")
            label = field(b.get("label"), f"guest {g['id']} backup.label")
            labels.setdefault(label, ip)
            dest_rows.append({"label": label, "type": b.get("type"), "sources": sources})
            if running:
                guests.append([label, field(ip, f"guest {g['id']} ip"),
                               field(b.get("type"), f"guest {g['id']} backup.type"),
                               field(b.get("jump"), f"guest {g['id']} backup.jump", "-"),
                               ",".join(pause) or "-", " ".join(sources)])

    standalone = []
    for h in hosts.get("physical_hosts") or []:
        b = h.get("backup")
        if not b:
            continue
        sources = word_list(b.get("sources"), f"host {h['id']} backup.sources")
        label = field(b.get("label"), f"host {h['id']} backup.label")
        labels.setdefault(label, h.get("ip"))
        dest_rows.append({"label": label, "type": b.get("type"), "sources": sources})
        if not sources:
            continue
        standalone.append([label, field(h.get("ip"), f"host {h['id']} ip"),
                           field(h.get("ssh_user"), f"host {h['id']} ssh_user"),
                           field(b.get("type"), f"host {h['id']} backup.type"),
                           field(b.get("jump"), f"host {h['id']} backup.jump", "-"),
                           " ".join(sources)])

    seen: set[str] = set()
    for r in dest_rows:
        if r["label"] in seen:
            raise PlanError(f"duplicate backup label {r['label']}: destination paths would collide")
        seen.add(r["label"])
    problems = check_destinations(dest_rows)
    if problems:
        raise PlanError("backup destination problems:\n  " + "\n  ".join(problems))

    postgres = []
    for t in cfg.get("pg_targets") or []:
        label = t["label"]
        guest = t.get("guest", label)
        if guest not in labels:
            where = "" if guest == label else f" (guest {guest})"
            raise PlanError(f"pg_target {label}{where} matches no backup label in hosts.yml")
        if guest != label and label in labels:
            raise PlanError(f"pg_target {label}: has guest {guest}, but {label} is a backup label too")
        scope = t.get("scope")
        if scope not in ("cluster", "database"):
            raise PlanError(f"pg_target {label}: scope must be cluster or database")
        if scope == "database" and not t.get("database"):
            raise PlanError(f"pg_target {label}: scope database needs a database name")
        postgres.append([field(label, "pg_target label"), field(labels[guest], f"pg_target {label} address"),
                         field(t.get("container"), f"pg_target {label} container"),
                         field(t.get("user"), f"pg_target {label} user"), scope,
                         field(t.get("database") if scope == "database" else None, "database", "-")])

    for _, names in holds.values():
        names += [f"postgres:{t['label']}" for t in cfg.get("pg_targets") or []
                  if f"guest:{t.get('guest', t['label'])}" in names]

    backup = cfg.get("backup") or {}
    name = backup.get("runner")
    hits = [g for g in all_guests if g.get("name") == name]
    if len(hits) != 1:
        raise PlanError(f"backup.runner {name!r} must name exactly one guest (found {len(hits)})")
    schedule = str(backup.get("schedule", "0 4 * * *"))
    if not SCHEDULE_RE.fullmatch(schedule):
        raise PlanError(f"backup.schedule {schedule!r} is not a five-field cron schedule")
    r = hits[0]
    runner = [[field(r["id"], "runner id"), field(r["node"], "runner node"),
               field(r.get("ip"), "runner ip", "-"), schedule]]

    targets = sorted([f"guest:{g[0]}" for g in guests] + [f"standalone:{s[0]}" for s in standalone]
                     + [f"postgres:{p[0]}" for p in postgres] + [f"k3s:{k[0]}" for k in k3s])
    return {"guests": guests, "standalone": standalone, "postgres": postgres,
            "k3s": k3s, "runner": runner, "targets": [[t] for t in targets],
            # not a KIND: for check-app-data-freshness.py, stopped guests too
            "by_vmid": holds}


def main(argv: list[str]) -> int:
    kinds = ("guests", "standalone", "postgres", "k3s", "runner", "targets", "check", "run")
    if len(argv) != 2 or argv[1] not in kinds:
        print(f"usage: {Path(argv[0]).name} {{{','.join(kinds)}}}", file=sys.stderr)
        return 2
    inventory_dir = Path(os.environ.get("HOMELAB_INVENTORY_DIR") or ROOT / "inventory")
    try:
        plan = load(inventory_dir)
    except PlanError as exc:
        print(f"backup plan: {exc}", file=sys.stderr)
        return 1
    if argv[1] == "run":
        for kind in ("guests", "standalone", "postgres", "k3s"):
            for row in plan[kind]:
                print(kind, *row, sep="\t")
        return 0
    if argv[1] == "check":
        print("OK: backup plan: " + ", ".join(f"{len(v)} {k}" for k, v in plan.items() if k != "by_vmid"))
        return 0
    sys.stdout.write("".join("\t".join(row) + "\n" for row in plan[argv[1]]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
