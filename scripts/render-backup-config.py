#!/usr/bin/env python3
"""Render config/hosts.yaml (backup runner manifest) from the inventory.

Sources: inventory/hosts.yml (hosts, guests, their `backup:` fields) and
inventory/backup.yml (runner settings). Do not edit config/hosts.yaml by hand.

Usage:
  python3 scripts/render-backup-config.py           # write config/hosts.yaml
  python3 scripts/render-backup-config.py --check   # exit 1 if it is stale
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "config/hosts.yaml"


def _as_read(v) -> str:
    """A scalar as the bash readers print it (lib-config.sh: bools lowercase)."""
    if isinstance(v, bool):
        return "true" if v else "false"
    return "" if v is None else str(v)


def q(v) -> str:
    """Flow-style scalar that PyYAML reads back as the same text.

    Plain when that is safe; otherwise a double-quoted (JSON-escaped, so
    backslashes and newlines survive) string. A value YAML would read as
    another type (yes, null, 0123, 1e3) is quoted, so it stays text.
    """
    s = _as_read(v)
    if s and not any(c in s for c in ":{}[],#&*!|>'\"%@` \\\n\t") and s != "-":
        try:
            if _as_read(yaml.safe_load(s)) == s:
                return s
        except yaml.YAMLError:
            pass
    return json.dumps(s, ensure_ascii=False)


def row(d: dict) -> str:
    out = "{ " + ", ".join(f"{k}: {q(v)}" for k, v in d.items()) + " }"
    back = yaml.safe_load(out)
    for k, v in d.items():  # what the runner will read is what we meant
        if _as_read(back.get(k)) != _as_read(v):
            sys.exit(f"render: {k}={v!r} would read back as {back.get(k)!r}")
    return out


LABEL_RE = re.compile(r"[a-z0-9][a-z0-9-]*")


def slug(src: str) -> str:
    """Destination dir name for a source, exactly as backup-app-data.sh builds it."""
    if src.startswith("sqlite:"):
        return "sqlite_" + src[len("sqlite:"):].lstrip("/").replace("/", "_")
    return src.lstrip("/").replace("/", "_")


def check_destinations(rows: list[dict]) -> list[str]:
    """Problems that would make two sources share a backup path.

    rows: {"blabel", "btype", "sources"} as rendered. Validation only: an
    existing destination is never renamed or migrated.
    """
    problems, owner = [], {}
    for r in rows:
        label = r["blabel"]
        if not label:
            continue
        if not LABEL_RE.fullmatch(label):
            problems.append(f"backup label {label!r}: use lowercase letters, digits and '-'")
        if r["btype"] not in ("docker", "native"):
            problems.append(f"backup label {label}: type must be docker or native")
        for src in r["sources"].split():
            path = src[len("sqlite:"):] if src.startswith("sqlite:") else src
            if not path.startswith("/") or "/../" in path + "/" or "/./" in path + "/":
                problems.append(f"{label}: source {src!r} must be an absolute, normalised path")
            dest = f"{r['btype']}/{label}/{slug(src)}"
            if dest in owner and owner[dest] != src:
                problems.append(f"{label}: {owner[dest]!r} and {src!r} both map to {dest}")
            owner.setdefault(dest, src)
            if slug(src) == "volumes" and r["btype"] == "docker":
                problems.append(f"{label}: source {src!r} collides with the volumes/ directory")
    return problems


def render() -> str:
    hosts = yaml.safe_load((ROOT / "inventory/hosts.yml").read_text())
    cfg = yaml.safe_load((ROOT / "inventory/backup.yml").read_text())
    phys = {h["id"]: h for h in hosts["physical_hosts"]}
    labels: dict[str, str] = {}

    guests = []
    for kind, typ in (("lxc", "lxc"), ("vm", "vm")):
        for g in hosts["guests"][kind]:
            b = g.get("backup") or {}
            ip = g["ip"]
            if b and ip == "dhcp":
                sys.exit(f"guest {g['id']} has backup fields but a DHCP address")
            if b:
                labels[b["label"]] = ip
            row_ = {
                "vmid": g["id"], "node": g["node"], "name": g["name"], "ip": ip,
                "type": typ, "enabled": "true" if g["state"] == "running" else "false",
                "role": g.get("role", ""), "stack": " ".join(g.get("stacks", [])),
                "blabel": b.get("label", ""), "btype": b.get("type", ""),
                "bjump": b.get("jump", "-"), "sources": " ".join(b.get("sources", [])),
            }
            # pause: sources whose stack is frozen (docker compose pause), not
            # stopped, for the copy: a restart would lose in-memory state
            # (OpenBao reseals on every start).
            pause = b.get("pause") or []
            if pause:
                if b.get("type") != "docker" or not set(pause) <= set(b.get("sources", [])):
                    sys.exit(f"guest {g['id']}: backup.pause must list docker sources of the same guest")
                row_["bpause"] = ",".join(pause)
            guests.append(row_)
    guests.sort(key=lambda r: r["vmid"])

    standalone = []
    for h in hosts["physical_hosts"]:
        b = h.get("backup")
        if not b:
            continue
        labels[b["label"]] = h["ip"]
        standalone.append({
            "name": h["id"], "ip": h["ip"],
            "ssh_user": h.get("ssh_user", ""), "stacks": " ".join(h.get("stacks", [])),
            "blabel": b["label"], "btype": b["type"], "bjump": b.get("jump", "-"),
            "sources": " ".join(b["sources"]),
        })

    pg = []
    for t in cfg["pg_targets"]:
        label = t["label"]
        if label not in labels:
            sys.exit(f"pg_target {label} matches no backup label in inventory/hosts.yml")
        scope = t.get("scope")
        if scope not in ("cluster", "database"):
            sys.exit(f"pg_target {label}: scope must be cluster or database")
        if scope == "database" and not t.get("database"):
            sys.exit(f"pg_target {label}: scope database needs a database name")
        for k in ("container", "user"):
            if not t.get(k):
                sys.exit(f"pg_target {label}: {k} is required")
        pg.append({"blabel": label, "ip": labels[label], "container": t["container"],
                   "user": t["user"], "scope": scope, "database": t.get("database", "")})

    problems = check_destinations(guests + standalone)
    if problems:
        sys.exit("backup destination problems:\n  " + "\n  ".join(problems))

    # Every target the runner must process, in the runner's own naming.
    # backup-app-data.sh refuses to run if what it parses differs from this.
    seen: set[str] = set()
    for b in [g["blabel"] for g in guests if g["blabel"]] + [s["blabel"] for s in standalone]:
        if b in seen:
            sys.exit(f"duplicate backup label {b}: destination paths would collide")
        seen.add(b)
    expected = (
        [f"guest:{g['blabel']}" for g in guests if g["blabel"] and g["enabled"] == "true"]
        + [f"standalone:{s['blabel']}" for s in standalone if s["sources"]]
        + [f"postgres:{p['blabel']}" for p in pg]
        + [f"k3s:{g['name']}" for g in guests if g["role"] == "k3s" and g["enabled"] == "true"]
    )

    nodes = [{"name": n, "ip": phys[n]["ip"], "ssh_user": "npburney"}
             for n in hosts["proxmox_cluster"]["nodes"]]
    k3s = dict(cfg["k3s"])
    k3s["nodes"] = [g["name"] for g in hosts["guests"]["vm"] if g.get("role") == "k3s"]

    out = [
        "# GENERATED by scripts/render-backup-config.py — do not edit.",
        "# Edit inventory/hosts.yml (per-host `backup:` fields) or",
        "# inventory/backup.yml, then run: make render",
        "# Manifest for scripts/backup-app-data.sh on the runner (LXC 115).",
        "",
        yaml.safe_dump({"network": cfg["network"], "nas": cfg["nas"]}, sort_keys=False).rstrip(),
        "",
        "proxmox_nodes:",
        *[f"  - {row(n)}" for n in nodes],
        "",
        "guests:",
        *[f"  - {row(g)}" for g in guests],
        "",
        "pg_targets:",
        *[f"  - {row(p)}" for p in pg],
        "",
        "standalone:",
        *[f"  - {row(s)}" for s in standalone],
        "",
        yaml.safe_dump({"k3s": k3s}, sort_keys=False, default_flow_style=None).rstrip(),
        "",
        yaml.safe_dump({"backup": cfg["backup"]}, sort_keys=False, default_flow_style=False).rstrip(),
        "",
        "# Targets backup-app-data.sh must discover (it aborts on any difference).",
        "backup_targets:",
        *[f"  - {q(t)}" for t in expected],
        "",
    ]
    return "\n".join(out)


def main() -> int:
    text = render()
    yaml.safe_load(text)  # must parse; rows are checked field by field in row()
    if "--check" in sys.argv:
        if not OUT.exists() or OUT.read_text() != text:
            print(f"STALE: {OUT.relative_to(ROOT)}; run: make render")
            return 1
        print(f"OK: {OUT.relative_to(ROOT)} matches the inventory")
        return 0
    OUT.write_text(text)
    print(f"wrote {OUT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
