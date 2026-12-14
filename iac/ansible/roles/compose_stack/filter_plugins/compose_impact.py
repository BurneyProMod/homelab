"""Decide what a Compose stack deploy has to activate.

compose_impact(cfg, changed, stage_dir, live_dir, existing=None)
    cfg      parsed `docker compose config --format json` of the candidate,
             rendered with the stage directory as project directory
    changed  paths (relative to the stack directory) of changed config files
    Returns {"restart": [...], "build": [...], "unmapped": [...],
             "network_children": {parent: [child, ...]}}
    restart  services that bind-mount (or use as a `configs:`/`secrets:` file) a changed
             path, plus every service sharing the network namespace of one of
             them (network_mode: service:X), transitively, parents first
    build    services whose build context contains a changed path
    unmapped changed paths that no service mounts or builds from
    existing services that had a container before the deploy (None = all).
             A service without one is created by `up -d` with the new files
             (building its image if missing), so it is not restarted or
             rebuilt on top of that.

compose_unhealthy(ps_stdout, cfg, only=None, ignore=None)
    `docker compose ps -a --format json` output (one JSON array or JSON lines)
    -> list of "service: reason" for services that are not up and healthy.
    `only` limits the check to some services (None = all); `ignore` names
    services to skip (e.g. already unhealthy before the deploy). A container
    that exited 0 from a service with restart "no" (an init job) is fine.

compose_ids(ps_stdout) -> {service: container id}

compose_recreated_children(ps_before, ps_after, network_children)
    -> children (network_mode: service:<parent>) of every parent whose
    container is new or was replaced. Such a child is attached to the old
    container ID and must be recreated, not restarted.

compose_preexisting_bad(ps_stdout, cfg)
    -> services that had a container before the deploy that was not up and
    healthy (services without a container are new and are not excused).
"""

import json
import posixpath


def _rel(path, stage_dir, live_dir):
    """Path relative to the stack directory, or None if outside it."""
    if not path:
        return None
    path = posixpath.normpath(path)
    for base in (stage_dir, live_dir):
        base = posixpath.normpath(base)
        if path == base:
            return "."
        if path.startswith(base + "/"):
            return posixpath.relpath(path, base)
    return None


def _covers(mount_rel, changed_rel):
    return mount_rel == "." or changed_rel == mount_rel or changed_rel.startswith(mount_rel + "/")


def _network_children(services):
    children = {}
    for name, svc in services.items():
        mode = (svc or {}).get("network_mode") or ""
        if mode.startswith("service:"):
            children.setdefault(mode.split(":", 1)[1], []).append(name)
    return {k: sorted(v) for k, v in children.items()}


def compose_impact(cfg, changed, stage_dir, live_dir, existing=None):
    services = (cfg or {}).get("services") or {}
    top_files = dict((cfg or {}).get("configs") or {})
    top_files.update({("secret", k): v for k, v in ((cfg or {}).get("secrets") or {}).items()})
    changed = sorted(set(changed or []))
    mounted, build, used = set(), set(), set()

    for name, svc in services.items():
        svc = svc or {}
        sources = []
        for vol in svc.get("volumes") or []:
            if isinstance(vol, dict) and vol.get("type") == "bind":
                sources.append(vol.get("source"))
        for ref in svc.get("configs") or []:
            src = ref.get("source") if isinstance(ref, dict) else ref
            sources.append((top_files.get(src) or {}).get("file"))
        for ref in svc.get("secrets") or []:
            src = ref.get("source") if isinstance(ref, dict) else ref
            sources.append((top_files.get(("secret", src)) or {}).get("file"))
        rels = [r for r in (_rel(s, stage_dir, live_dir) for s in sources) if r]
        for c in changed:
            if any(_covers(r, c) for r in rels):
                mounted.add(name)
                used.add(c)
        ctx = (svc.get("build") or {}).get("context")
        ctx_rel = _rel(ctx, stage_dir, live_dir) if ctx else None
        if ctx_rel:
            for c in changed:
                if _covers(ctx_rel, c):
                    build.add(name)
                    used.add(c)

    children = _network_children(services)
    order, seen = [], set()

    def visit(name):
        if name in seen:
            return
        seen.add(name)
        order.append(name)
        for child in children.get(name, []):
            visit(child)

    # A rebuilt service is recreated by `up --build`; its netns children
    # still have to follow it, so they join the restart set.
    for name in sorted(mounted):
        visit(name)
    for name in sorted(build):
        for child in children.get(name, []):
            visit(child)

    keep = (lambda s: True) if existing is None else (lambda s: s in set(existing))
    return {
        "restart": [s for s in order if s not in build and keep(s)],
        "build": sorted(s for s in build if keep(s)),
        "unmapped": [c for c in changed if c not in used],
        "network_children": children,
    }


def _ps_rows(stdout):
    stdout = (stdout or "").strip()
    if not stdout:
        return []
    if stdout.startswith("["):
        return json.loads(stdout)
    return [json.loads(line) for line in stdout.splitlines() if line.strip()]


def compose_ids(ps_stdout):
    return {r.get("Service"): r.get("ID") for r in _ps_rows(ps_stdout)}


def compose_unhealthy(ps_stdout, cfg, only=None, ignore=None):
    services = (cfg or {}).get("services") or {}
    if only is not None:
        services = {k: v for k, v in services.items() if k in set(only)}
    services = {k: v for k, v in services.items() if k not in set(ignore or [])}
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


def compose_recreated_children(ps_before, ps_after, network_children):
    before, after = compose_ids(ps_before), compose_ids(ps_after)
    out = []
    for parent, children in sorted((network_children or {}).items()):
        if after.get(parent) and after.get(parent) != before.get(parent):
            # A child without a container before was just created by `up`,
            # already attached to the new parent.
            out.extend(c for c in children if c not in out and c in before)
    return out


def compose_preexisting_bad(ps_stdout, cfg):
    return [b.split(":", 1)[0] for b in compose_unhealthy(ps_stdout, cfg)
            if not b.endswith(": no container")]


class FilterModule:
    def filters(self):
        return {"compose_impact": compose_impact, "compose_unhealthy": compose_unhealthy,
                "compose_ids": compose_ids,
                "compose_recreated_children": compose_recreated_children,
                "compose_preexisting_bad": compose_preexisting_bad}
