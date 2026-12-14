#!/usr/bin/env python3
"""Compare collected live state (scripts/audit/collect.sh) with the repo.

Prints a Markdown drift report. Each finding is one table row:
area | item | repo says | live says. Exit 1 if any drift was found, 2 if the
evidence is incomplete or unreadable (a crash is never reported as drift).

Usage: python3 scripts/audit/compare.py [raw_dir] > report.md
"""
from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import sys
from pathlib import Path

import yaml



def _crash(kind, value, tb):  # an error must not look like "drift" (exit 1)
    sys.__excepthook__(kind, value, tb)
    sys.stdout.flush()
    os._exit(2)


sys.excepthook = _crash

ROOT = Path(__file__).resolve().parents[2]
RAW = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else sorted((ROOT / "audit").glob("*/raw"))[-1]

# Live compose file -> tracked repo file, from each stack's `live-path` file.
TRACKED_COMPOSE: dict[str, str] = {}
for p in glob.glob(str(ROOT / "iac/docker/*/*/compose.yaml")):
    host, stack = Path(p).parts[-3:-1]
    meta = Path(p).with_name("live-path")
    if meta.exists():
        TRACKED_COMPOSE[f"{host}:{meta.read_text().strip()}"] = str(Path(p).relative_to(ROOT))

# LXC mounts that always show as failed inside unprivileged containers.
NOISE_UNITS = re.compile(r"^(dev-mqueue|run-lock|tmp|run-rpc_pipefs|sys-kernel-.*)\.mount$")

rows: list[tuple[str, str, str, str]] = []


def drift(area: str, item: str, repo: object, live: object) -> None:
    rows.append((area, item, str(repo), str(live)))


def sections(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    name = None
    buf: list[str] = []
    for line in path.read_text(errors="replace").splitlines():
        if line.startswith("### "):
            if name is not None:
                out[name] = "\n".join(buf)
            name, buf = line[4:].strip(), []
        else:
            buf.append(line)
    if name is not None:
        out[name] = "\n".join(buf)
    return out


def load(p: str):
    return yaml.safe_load((ROOT / p).read_text())


inv = load("inventory/hosts.yml")
KNOWN_FAILED = {f"{h['id']}:{u}" for h in inv["physical_hosts"] for u in h.get("known_failed_units", [])}
UNMANAGED = {f"{h['id']}:{x}" for h in inv["physical_hosts"] for x in h.get("unmanaged_stacks", [])}
backup_cfg = load("config/hosts.yaml")
pve = sections(RAW / "pve-cluster.txt")
resources = json.loads(pve["resources"])
live_guests = {r["vmid"]: r for r in resources if r.get("type") in ("lxc", "qemu")}
live_nodes = {r["node"]: r for r in resources if r.get("type") == "node"}
configs = {}
for key, body in pve.items():
    m = re.match(r"config (lxc|qemu) (\d+) (\S+)", key)
    if m:
        configs[int(m.group(2))] = json.loads(body)

# ---- Proxmox nodes ---------------------------------------------------------
version_line = pve["version"].strip()
for h in inv["physical_hosts"]:
    if h["id"].startswith("pve-"):
        node = sections(RAW / f"{h['id']}.txt")
        kernel = re.search(r"kernel=(\S+)", node["meta"]).group(1)
        pvev = re.search(r"pve-manager/([\d.]+)", version_line).group(1)
        if pvev not in h["os"] or kernel not in h["os"]:
            drift("proxmox", f"{h['id']} os", h["os"], f"Proxmox VE {pvev}, kernel {kernel}")

# ---- Guests: inventory/hosts.yml ------------------------------------------
def live_ip(cfg: dict) -> str:
    net = cfg.get("net0", "")
    m = re.search(r"ip=([^,/]+)", net)
    return m.group(1) if m else "?"


def root_disk(cfg: dict, kind: str) -> str:
    disk = cfg.get("rootfs") if kind == "lxc" else next(
        (cfg[k] for k in ("scsi0", "virtio0", "sata0") if k in cfg), "")
    m = re.match(r"([^:]+):[^,]+.*size=(\d+[GMT])", disk)
    return f"{m.group(1)} {m.group(2).rstrip('G')} GB" if m else disk


inv_guests = {}
for kind, key in (("lxc", "lxc"), ("vm", "qemu")):
    for g in inv["guests"][kind]:
        inv_guests[g["id"]] = (g, key)

for vmid, (g, kind) in sorted(inv_guests.items()):
    live = live_guests.get(vmid)
    if not live:
        drift("guests", f"{vmid} {g['name']}", "present", "absent")
        continue
    cfg = configs.get(vmid, {})
    checks = {
        "name": (g["name"], live["name"]),
        "node": (g["node"], live["node"]),
        "state": (g["state"], live["status"]),
        "onboot": (g.get("onboot"), cfg.get("onboot", 0)),
        "vcpu": (g.get("vcpu"), cfg.get("cores", cfg.get("sockets"))),
        "ram_mb": (g.get("ram_mb"), cfg.get("memory")),
        "root_disk": (g.get("root_disk"), root_disk(cfg, kind)),
    }
    if kind == "lxc":
        checks["ip"] = (g.get("ip"), live_ip(cfg))
    for field, (want, have) in checks.items():
        if str(want) != str(have):
            drift("guests", f"{vmid} {g['name']} {field}", want, have)
    if cfg.get("startup"):
        drift("guests", f"{vmid} {g['name']} startup", "(not recorded)", cfg["startup"])
for vmid, live in sorted(live_guests.items()):
    if vmid not in inv_guests:
        drift("guests", f"{vmid} {live['name']}", "absent", f"{live['status']} on {live['node']}")

# ---- HA --------------------------------------------------------------------
live_ha = sorted(r["sid"] for r in json.loads(pve["ha"]))
inv_ha = sorted(r["guest"] for r in inv["proxmox_cluster"].get("ha_resources", []))
if live_ha != inv_ha:
    drift("proxmox", "HA resources", inv_ha, live_ha)

# ---- vzdump coverage -------------------------------------------------------
covered: set[int] = set()
for m in re.finditer(r"^\s*vmid\s+(\S+)", pve["jobs"], re.M):
    covered |= {int(x) for x in m.group(1).split(",")}
for vmid, live in sorted(live_guests.items()):
    if vmid not in covered:
        drift("backups", f"vzdump {vmid} {live['name']}", "(expected in a job)", "in no vzdump job")

# ---- config/hosts.yaml (backup runner manifest) ---------------------------
for g in backup_cfg["guests"]:
    vmid = g["vmid"]
    live = live_guests.get(vmid)
    tag = f"{vmid} {g['name']}"
    if not live:
        if g.get("enabled"):
            drift("config/hosts.yaml", tag, "enabled", "guest absent")
        else:
            drift("config/hosts.yaml", tag, "listed (disabled)", "guest absent: stale entry")
        continue
    if g["node"] != live["node"]:
        drift("config/hosts.yaml", f"{tag} node", g["node"], live["node"])
    ip = live_ip(configs.get(vmid, {})) if g["type"] == "lxc" else None
    if ip and g["ip"] != ip:
        drift("config/hosts.yaml", f"{tag} ip", g["ip"], ip)
    if not g.get("enabled") and live["status"] == "running":
        drift("config/hosts.yaml", f"{tag} enabled", "false (not backed up)", "running")
inv_ids = {g["vmid"] for g in backup_cfg["guests"]}
for vmid, live in sorted(live_guests.items()):
    if vmid not in inv_ids:
        drift("config/hosts.yaml", f"{vmid} {live['name']}", "absent", "present")

# ---- Per-host probes -------------------------------------------------------
containers: dict[str, list[dict]] = {}
for f in sorted(RAW.glob("*.txt")):
    host = f.stem
    if host.startswith(("pve-cluster", "k8s-")):
        continue
    s = sections(f)
    failed = [u for u in s.get("systemd_failed", "").split()
              if not NOISE_UNITS.match(u) and f"{host}:{u}" not in KNOWN_FAILED]
    for u in failed:
        drift("systemd", f"{host} {u}", "(healthy)", "failed")
    cs = []
    for line in s.get("docker", "").splitlines():
        if line.startswith("{"):
            cs.append(json.loads(line))
    containers[host] = cs
    hashes = {}
    for line in s.get("compose_files", "").splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and len(parts[0]) == 64:
            hashes[parts[1]] = parts[0]
    for path, digest in sorted(hashes.items()):
        hostkey = re.sub(r"^ct\d+-", "", host)
        if f"{hostkey}:{path}" in UNMANAGED:
            continue
        repo = TRACKED_COMPOSE.get(f"{hostkey}:{path}") or TRACKED_COMPOSE.get(f"_shared:{path}")
        if not repo:
            drift("compose", f"{host} {path}", "untracked", "live")
        elif (ROOT / repo).exists():
            local = hashlib.sha256((ROOT / repo).read_bytes()).hexdigest()
            if local != digest:
                drift("compose", f"{host} {path}", f"{repo} (differs)", "live differs")

# ---- Container policy ------------------------------------------------------
for host, cs in containers.items():
    for c in cs:
        name = c["name"].lstrip("/")
        if c["state"] != "running":
            if c["project"]:
                drift("containers", f"{host} {name}", "(compose service)", f"{c['state']}")
            else:
                drift("containers", f"{host} {name}", "(none)", f"stray {c['state']} container, no compose project")
            continue
        if c["restart"] not in ("unless-stopped", "always"):
            drift("containers", f"{host} {name} restart", "unless-stopped", c["restart"] or "no")
        if c["health"] == "unhealthy":
            drift("containers", f"{host} {name}", "healthy", "unhealthy")

# ---- Kubernetes ------------------------------------------------------------
k8s = json.loads((RAW / "k8s-workloads.txt").read_text())
tracked = ""
for p in (ROOT / "iac/kubernetes").rglob("*.yaml"):
    tracked += p.read_text()
for item in k8s["items"]:
    kind, meta = item["kind"], item["metadata"]
    ns, name = meta.get("namespace", ""), meta["name"]
    if ns in ("kube-system", "kube-state-metrics") or kind == "Service" and name == "kubernetes":
        continue
    if not re.search(rf"^\s*name:\s*{re.escape(name)}\s*$", tracked, re.M):
        drift("k8s", f"{kind} {ns}/{name}", "untracked", "live")
diff_rc = (RAW / "k8s-diff.rc").read_text()
if "exit=1" in diff_rc:
    drift("k8s", "kubectl diff iac/kubernetes", "clean", "drift (see raw/k8s-diff.txt)")
elif "exit=0" not in diff_rc:
    raise RuntimeError(f"kubectl diff failed, see raw/k8s-diff.txt: {diff_rc.strip()}")

# ---- Output ----------------------------------------------------------------
print(f"# Drift report ({RAW.parent.name})\n")
print(f"Raw evidence: `{RAW.relative_to(ROOT)}` (gitignored). {len(rows)} findings.\n")
area = None
for r in sorted(rows, key=lambda r: r[0]):
    if r[0] != area:
        area = r[0]
        print(f"\n## {area}\n\n| item | repo says | live says |\n|---|---|---|")
    print(f"| {r[1]} | {r[2]} | {r[3]} |")
sys.exit(1 if rows else 0)
