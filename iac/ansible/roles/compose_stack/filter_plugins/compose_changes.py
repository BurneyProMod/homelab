"""What a Compose stack deploy changes, and whether the stack is healthy.

`docker compose up -d` reconciles everything in the Compose model: the
compose file, .env, extends files, images and network-namespace children
(a service with network_mode: service:X is recreated with X). `up --build`
rebuilds build contexts from cache. What it cannot see is new content in a
bind-mounted file: that needs a restart, and a single-file bind mount keeps
the old content even for a signal reload. Checked against Docker 29.10 and
Compose v5.8.1 (tests/integration/compose.sh). So restarts are declared in
compose.yaml, never inferred:

    services:
      prometheus:
        volumes: ["./prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro"]
        x-homelab-on-change: {restart: [prometheus/]}   # a file, or a dir ending in /
    x-homelab-no-restart: [README.md]                   # changes that need nothing

A service that shares another's network namespace follows its restarts with
depends_on: {X: {restart: true}} (Compose's own rule).

compose_restarts(raw_compose, changed_files)
    raw_compose   the stack's compose.yaml as parsed YAML. Not `compose config`:
                  it drops service-level x- fields.
    changed_files changed managed files, relative to the stack directory
    -> {"restart": [...], "build": [...], "undeclared": [...]}
    A file in a service's build context counts as declared (up --build).

compose_model_changes(before, after, stage_dir, live_dir)
    two `docker compose config --format json` models (before = live, may be {};
    after = the candidate, rendered in stage_dir)
    -> {"image": [...], "environment": [...], "other": [...], "new": [...],
        "removed": [...]} service names, never values.

compose_unhealthy(ps_stdout, cfg, ignore=None)
    `docker compose ps -a --format json` output -> "service: reason" for
    services that are not running and healthy. `ignore` skips services (e.g.
    already unhealthy before the deploy). An exited-0 container of a service
    with restart "no" (an init job) is fine; services in profiles are skipped.

compose_services(ps_stdout) -> services that have a container.

compose_preexisting_bad(ps_stdout, cfg)
    -> services that had a container before the deploy that was not healthy.
"""
import json
import posixpath
from pathlib import Path

ON_CHANGE = "x-homelab-on-change"
NO_RESTART = "x-homelab-no-restart"


def compose_files(source, compose_name="compose.yaml", env=None, secrets=None):
    """One controller-side file list for policy, staging, rollback and deploy."""
    source = Path(source)
    files = [{"src": str(source / "compose.yaml"), "dest": compose_name, "kind": "compose"}]
    skip = {"compose.yaml", "live-path", ".env.example", "tmpl.yml.example"}
    for path in sorted(source.rglob("*")):
        if path.name in skip or "__pycache__" in path.parts or path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(source).as_posix()
        kind = "template" if rel.endswith(".j2") else "config"
        files.append({"src": str(path), "dest": rel.removesuffix(".j2"), "kind": kind})
    if env and Path(env).is_file():
        files.append({"src": env, "dest": ".env", "kind": "env"})
    if secrets and Path(secrets).is_dir():
        for path in sorted(Path(secrets).rglob("*")):
            if path.is_file() and not path.is_symlink():
                files.append({"src": str(path), "dest": path.relative_to(secrets).as_posix(), "kind": "secret"})
    return files


def _norm(declared):
    declared = str(declared)
    while declared.startswith("./"):
        declared = declared[2:]
    return declared


def _covers(declared, path):
    declared = _norm(declared)
    return path.startswith(declared) if declared.endswith("/") else path == declared


def _build_prefix(svc):
    build = svc.get("build")
    if build is None:
        return None
    ctx = build if isinstance(build, str) else (build.get("context") or ".")
    ctx = posixpath.normpath(_norm(ctx) or ".")
    return "" if ctx == "." else ctx + "/"


def compose_restarts(raw_compose, changed_files):
    services = (raw_compose or {}).get("services") or {}
    no_restart = (raw_compose or {}).get(NO_RESTART) or []
    restart, build, undeclared = set(), set(), []
    for path in sorted(set(changed_files or [])):
        hit = False
        for name, svc in services.items():
            svc = svc or {}
            if any(_covers(d, path) for d in (svc.get(ON_CHANGE) or {}).get("restart") or []):
                hit = True
                restart.add(name)
            prefix = _build_prefix(svc)
            if prefix is not None and path.startswith(prefix):
                hit = True
                build.add(name)
        if not hit and not any(_covers(d, path) for d in no_restart):
            undeclared.append(path)
    return {"restart": sorted(restart - build), "build": sorted(build), "undeclared": undeclared}


def compose_declaration_errors(raw_compose):
    """Declarations that name nothing: an unknown key, or a non-list."""
    out = []
    for name, svc in ((raw_compose or {}).get("services") or {}).items():
        decl = (svc or {}).get(ON_CHANGE)
        if decl is None:
            continue
        if not isinstance(decl, dict) or set(decl) - {"restart"} or not isinstance(decl.get("restart"), list):
            out.append(f"{name}: {ON_CHANGE} must be {{restart: [path, ...]}}")
    if not isinstance((raw_compose or {}).get(NO_RESTART) or [], list):
        out.append(f"{NO_RESTART} must be a list of paths")
    return out


def compose_model_changes(before, after, stage_dir=None, live_dir=None):
    if stage_dir and live_dir:
        # The candidate was rendered in the stage directory: compare its paths
        # as they will be in the live one.
        after = json.loads(json.dumps(after or {}).replace(
            json.dumps(stage_dir.rstrip("/"))[1:-1], json.dumps(live_dir.rstrip("/"))[1:-1]))
    old = (before or {}).get("services") or {}
    new = (after or {}).get("services") or {}
    out = {"image": [], "environment": [], "other": [], "new": [], "removed": sorted(set(old) - set(new))}
    for name in sorted(new):
        if name not in old:
            out["new"].append(name)
            continue
        a, b = dict(old[name] or {}), dict(new[name] or {})
        for key in ("image", "environment"):
            if a.pop(key, None) != b.pop(key, None):
                out[key].append(name)
        if a != b:
            out["other"].append(name)
    return out


def _ps_rows(stdout):
    stdout = (stdout or "").strip()
    if not stdout:
        return []
    if stdout.startswith("["):
        return json.loads(stdout)
    return [json.loads(line) for line in stdout.splitlines() if line.strip()]


def compose_unhealthy(ps_stdout, cfg, ignore=None):
    services = {k: v for k, v in ((cfg or {}).get("services") or {}).items() if k not in set(ignore or [])}
    rows = {}
    for row in _ps_rows(ps_stdout):
        rows.setdefault(row.get("Service"), []).append(row)
    bad = []
    for name in sorted(services):
        svc = services[name] or {}
        if svc.get("profiles"):
            continue  # not started by a plain `up -d`
        got = rows.get(name)
        if not got:
            bad.append(f"{name}: no container")
            continue
        for row in got:
            state = (row.get("State") or "").lower()
            health = (row.get("Health") or "").lower()
            if state == "exited" and row.get("ExitCode") == 0 and svc.get("restart", "no") == "no":
                continue
            if state != "running":
                bad.append(f"{name}: {state or 'unknown'}")
            elif health and health != "healthy":
                bad.append(f"{name}: {health}")
    return bad


def compose_services(ps_stdout):
    """Services that have a container (any state)."""
    return sorted({r.get("Service") for r in _ps_rows(ps_stdout) if r.get("Service")})


def compose_preexisting_bad(ps_stdout, cfg):
    return [b.split(":", 1)[0] for b in compose_unhealthy(ps_stdout, cfg)
            if not b.endswith(": no container")]


class FilterModule:
    def filters(self):
        return {"compose_files": compose_files,
                "compose_restarts": compose_restarts,
                "compose_declaration_errors": compose_declaration_errors,
                "compose_model_changes": compose_model_changes,
                "compose_unhealthy": compose_unhealthy,
                "compose_services": compose_services,
                "compose_preexisting_bad": compose_preexisting_bad}
