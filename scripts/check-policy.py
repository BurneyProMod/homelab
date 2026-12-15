#!/usr/bin/env python3
"""Repository policy checks (run by `make validate`).

Rules:
  stacks   every iac/docker/<dir>/<stack>/ has compose.yaml and live-path, is
           listed in some host's `stacks:` in inventory/hosts.yml, and passes
           `docker compose config` (without interpolation); every stack a host
           lists exists, in its own dir or _shared.
  restart  every Compose service has restart: unless-stopped or always.
  health   every Compose service has a healthcheck (or inherits one from its
           image, declared in iac/docker/policy.yml), or is exempt there.
  probes   every k3s Deployment/StatefulSet container has liveness and
           readiness probes, or is exempt in iac/docker/policy.yml (an
           exemption for a container that no longer exists is an error).
  mounts   a Compose bind from under a guarded mount (policy.yml
           guarded_mounts, e.g. the mergerfs pool) sets
           bind.create_host_path: false (scripts/compose_policy.py).
  rollout  a k3s Deployment that mounts a ReadWriteOnce PVC uses strategy
           Recreate (scripts/k8s_policy.py).
  monitoring  dashboard queries name only scraped jobs/instances, and
           blackbox-icmp pings every always-on inventory host, guest and the
           Caddy VIP, nothing else; no alert that filters treats no data as
           alerting (scripts/monitoring_policy.py).
  secrets  no Compose environment entry that names a credential (PASSWORD,
           SECRET, TOKEN, ...) holds a literal value (scripts/compose_policy.py).
  socket   only a service named socket-proxy binds the Docker socket, read-only
           (scripts/compose_policy.py).
  env      .env.example lists every ${VAR} the compose file uses (and exists
           when it reads env_file .env), tmpl.yml.example every stack_secrets
           name its *.j2 templates use; no credential values in either
           (scripts/compose_policy.py).
  autoheal no service listed in policy.yml autoheal_never can be restarted by
           its host's autoheal (scripts/compose_policy.py).
  edge     inventory/network.yml public_hosts lists exactly the Caddy sites
           with their upstream, the auth Caddy enforces and the auth the app
           asks for; every site is LAN/WireGuard-gated unless declared public
           (scripts/edge_policy.py).
  changes  every file a stack deploys besides compose.yaml is declared:
           a service's x-homelab-on-change restart list, a build context, or
           x-homelab-no-restart (roles/compose_stack/filter_plugins/compose_changes.py).
  backup   every non-k3s guest in inventory/hosts.yml declares `backup:`
           (null = vzdump image only).

Exit 1 on any violation, 2 if `docker compose` is not available.
"""
from __future__ import annotations

import fnmatch
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(1, str(Path(__file__).resolve().parent.parent / "iac/ansible/roles/compose_stack/filter_plugins"))
from compose_changes import compose_declaration_errors, compose_restarts  # noqa: E402
from k8s_policy import manifest_violations, rollout_violations  # noqa: E402
from compose_policy import (autoheal_violations, config_file_credentials,  # noqa: E402
                            docker_socket_violations, env_example_violations,
                            literal_credentials, unguarded_binds)
from edge_policy import caddy_sites, edge_violations  # noqa: E402
from monitoring_policy import (alert_rule_violations, disk_rule_violations,  # noqa: E402
                               icmp_violations, rule_shape_violations,
                               selector_violations)

ROOT = Path(__file__).resolve().parents[1]
STACKS = ROOT / "iac/docker"
policy = yaml.safe_load((STACKS / "policy.yml").read_text()) or {}
HEALTH_EXEMPT = policy.get("healthcheck_exempt", {}) or {}
IMAGE_HEALTH = policy.get("image_healthcheck", {}) or {}
PROBE_EXEMPT = policy.get("probe_exempt", {}) or {}

errors: list[str] = []


def _die(msg: str) -> None:
    print(f"check-policy: {msg}", file=sys.stderr)
    sys.exit(2)


def require_compose() -> None:
    """The stacks rule needs the Docker CLI with the compose plugin."""
    if shutil.which("docker") is None:
        _die("`docker` not found on PATH; the stacks rule needs the Docker CLI "
             "with the compose plugin")
    res = subprocess.run(["docker", "compose", "version"], capture_output=True, text=True)
    if res.returncode:
        _die("`docker compose version` failed; install the compose plugin: "
             + (res.stderr or res.stdout).strip()[:200])


def err(rule: str, msg: str) -> None:
    errors.append(f"{rule:8} {msg}")


hosts = yaml.safe_load((ROOT / "inventory/hosts.yml").read_text())
listed: set[str] = set()
host_stacks: dict[str, list[str]] = {}
for h in hosts["physical_hosts"]:
    listed |= {f"{h['id']}/{s}" for s in h.get("stacks", [])}
    host_stacks[h["id"]] = h.get("stacks", [])
for kind in ("lxc", "vm"):
    for g in hosts["guests"][kind]:
        listed |= {f"{g['name']}/{s}" for s in g.get("stacks", [])}
        host_stacks[g["name"]] = g.get("stacks", [])
        if g.get("role") != "k3s" and "backup" not in g:
            err("backup", f"guest {g['id']} {g['name']}: no `backup:` field")

for entry in sorted(listed):
    d, st = entry.split("/", 1)
    if not (STACKS / d / st / "compose.yaml").exists():
        if not (STACKS / "_shared" / st / "compose.yaml").exists():
            err("stacks", f"{d}: lists stack {st!r} in inventory/hosts.yml, but there is "
                          f"no iac/docker/{d}/{st}/ or iac/docker/_shared/{st}/")
        listed.add(f"_shared/{st}")

require_compose()

def stack_files(stack_dir: Path) -> list[str]:
    """What roles/compose_stack deploys besides compose.yaml (.j2 as rendered)."""
    skip = {"compose.yaml", "live-path", ".env.example", "tmpl.yml.example"}
    out = []
    for f in sorted(stack_dir.rglob("*")):
        if f.is_file() and f.name not in skip and "__pycache__" not in f.parts:
            rel = f.relative_to(stack_dir).as_posix()
            out.append(rel[:-3] if rel.endswith(".j2") else rel)
    return out


used_exemptions: set[str] = set()
for compose in sorted(STACKS.glob("*/*/compose.yaml")):
    key = f"{compose.parent.parent.name}/{compose.parent.name}"
    if not (compose.parent / "live-path").exists():
        err("stacks", f"{key}: no live-path file")
    if key not in listed:
        err("stacks", f"{key}: not listed in any host's stacks: in inventory/hosts.yml")
    res = subprocess.run(
        ["docker", "compose", "-f", str(compose), "config", "-q", "--no-interpolate"],
        capture_output=True, text=True,
    )
    if res.returncode:
        err("stacks", f"{key}: docker compose config: {res.stderr.strip()[:200]}")
    doc = yaml.safe_load(compose.read_text())
    for v in unguarded_binds(doc, policy.get("guarded_mounts") or []):
        err("mounts", f"{key}/{v}")
    for v in literal_credentials(doc):
        err("secrets", f"{key}/{v}")
    for v in config_file_credentials(compose.parent):
        err("secrets", f"{key}/{v}")
    for v in docker_socket_violations(doc):
        err("socket", f"{key}/{v}")
    for v in env_example_violations(compose.parent):
        err("env", f"{key}: {v}")
    for v in compose_declaration_errors(doc):
        err("changes", f"{key}/{v}")
    for v in compose_restarts(doc, stack_files(compose.parent))["undeclared"]:
        err("changes", f"{key}: {v} changes would restart nothing (declare it, see the changes rule)")
    for name, svc in (doc.get("services") or {}).items():
        sid = f"{key}/{name}"
        if svc.get("restart") not in ("unless-stopped", "always"):
            err("restart", f"{sid}: restart is {svc.get('restart')!r}")
        hc = svc.get("healthcheck")
        image = str(svc.get("image", "")).split("@")[0]
        head, _, last = image.rpartition("/")
        image = (head + "/" if head else "") + last.split(":", 1)[0]
        image = image.removeprefix("docker.io/").removeprefix("library/")
        if hc and not hc.get("disable"):
            continue
        full = str(svc.get("image", "")).removeprefix("docker.io/")
        if image in IMAGE_HEALTH or any(":" in k and fnmatch.fnmatch(full, k) for k in IMAGE_HEALTH):
            continue
        if sid in HEALTH_EXEMPT:
            used_exemptions.add(sid)
            continue
        err("health", f"{sid}: no healthcheck (add one, or exempt it in iac/docker/policy.yml)")



def stack_doc(d: str, st: str) -> dict:
    """A host's compose doc for a stack ({} if missing: the stacks rule reports it)."""
    for f in (STACKS / d / st / "compose.yaml", STACKS / "_shared" / st / "compose.yaml"):
        if f.exists():
            return yaml.safe_load(f.read_text()) or {}
    return {}


AUTOHEAL_NEVER = policy.get("autoheal_never", {}) or {}
for d, sts in sorted(host_stacks.items()):
    if "autoheal" in sts:
        for v in autoheal_violations(stack_doc(d, "autoheal"),
                                     {st: stack_doc(d, st) for st in sts if st != "autoheal"},
                                     AUTOHEAL_NEVER):
            err("autoheal", f"{d}/{v}")

for sid in sorted(set(HEALTH_EXEMPT) - used_exemptions):
    err("health", f"{sid}: stale exemption in iac/docker/policy.yml")

used_probe_exemptions: set[str] = set()
for manifest in sorted((ROOT / "iac/kubernetes/apps").glob("*.yaml")):
    for doc in yaml.safe_load_all(manifest.read_text()):
        if not doc or doc.get("kind") not in ("Deployment", "StatefulSet"):
            continue
        meta = doc["metadata"]
        for c in doc["spec"]["template"]["spec"].get("containers", []):
            cid = f"{meta.get('namespace', 'default')}/{meta['name']}/{c['name']}"
            if cid in PROBE_EXEMPT:
                used_probe_exemptions.add(cid)
                continue
            missing = [p for p in ("livenessProbe", "readinessProbe") if p not in c]
            if missing:
                err("probes", f"{cid}: missing {', '.join(missing)}")

for cid in sorted(set(PROBE_EXEMPT) - used_probe_exemptions):
    err("probes", f"{cid}: stale exemption in iac/docker/policy.yml")

k8s_docs = [d for f in sorted((ROOT / "iac/kubernetes").rglob("*.yaml"))
            if f.name != "secrets.yaml"
            for d in yaml.safe_load_all(f.read_text()) if d]
for v in manifest_violations(k8s_docs):
    err("k8s-manifest", v)
for v in rollout_violations(k8s_docs):
    err("rollout", v)

MON = ROOT / "iac/docker/kwsdisplay/monitoring"
prom = yaml.safe_load((MON / "prometheus/prometheus.yml").read_text())
dashboards = {f.name: f.read_text()
              for f in sorted((MON / "grafana/provisioning/dashboards").glob("*.json"))}
for v in selector_violations(dashboards, prom):
    err("monitor", v)
for v in icmp_violations(yaml.safe_load((ROOT / "inventory/hosts.yml").read_text()),
                         yaml.safe_load((ROOT / "inventory/network.yml").read_text()), prom):
    err("monitor", v)
alert_rules = yaml.safe_load((MON / "grafana/provisioning/alerting/alert_rules.yml").read_text())
for v in alert_rule_violations(alert_rules) + rule_shape_violations(alert_rules):
    err("monitor", v)
for v in disk_rule_violations(yaml.safe_load((ROOT / "inventory/hosts.yml").read_text()), alert_rules):
    err("monitor", v)

network = yaml.safe_load((ROOT / "inventory/network.yml").read_text())
for v in edge_violations(caddy_sites((ROOT / "config/caddy/Caddyfile").read_text()),
                         network.get("public_hosts") or []):
    err("edge", v)

if errors:
    print("\n".join(errors))
    print(f"\npolicy: {len(errors)} violation(s)")
    sys.exit(1)
print("OK: policy (stacks, restart, health, probes, mounts, secrets, socket, env, changes, autoheal, rollout, monitoring, edge, backup)")
