"""Compose rules used by scripts/check-policy.py.

unguarded_binds(doc, prefixes): binds whose host source is under one of the
guarded mount prefixes (iac/docker/policy.yml guarded_mounts) but that would
let Docker create the source when it is missing (short syntax, or long
syntax without bind.create_host_path: false).
"""
from __future__ import annotations

import posixpath


def _under(path: str, prefixes: list[str]) -> bool:
    path = posixpath.normpath(path)
    return any(path == p or path.startswith(p.rstrip("/") + "/") for p in prefixes)


def unguarded_binds(doc: dict, prefixes: list[str]) -> list[str]:
    out = []
    for name, svc in ((doc or {}).get("services") or {}).items():
        for vol in (svc or {}).get("volumes") or []:
            if isinstance(vol, str):
                src = vol.split(":", 1)[0]
                if src.startswith("/") and _under(src, prefixes):
                    out.append(f"{name}: {src} (short syntax creates a missing source)")
            elif isinstance(vol, dict) and vol.get("type") == "bind":
                src = vol.get("source", "")
                if _under(src, prefixes) and (vol.get("bind") or {}).get("create_host_path", True) is not False:
                    out.append(f"{name}: {src} (needs bind.create_host_path: false)")
    return out


CREDENTIAL_WORDS = ("PASSWORD", "PASSWD", "SECRET", "TOKEN", "API_KEY", "PRIVATE_KEY")


def literal_credentials(doc: dict) -> list[str]:
    """Environment entries whose name looks like a credential and whose value
    is written into the compose file instead of coming from .env (${VAR}),
    a *_FILE path, or a compose secret."""
    out = []
    for name, svc in ((doc or {}).get("services") or {}).items():
        env = (svc or {}).get("environment") or {}
        if isinstance(env, list):
            env = dict(e.split("=", 1) if "=" in e else (e, None) for e in env)
        for key, value in env.items():
            if value is None or str(value) == "" or key.upper().endswith("_FILE"):
                continue
            if not any(w in key.upper() for w in CREDENTIAL_WORDS):
                continue
            if "${" in str(value) or str(value).startswith("/run/secrets/"):
                continue
            out.append(f"{name}: {key} is a literal (move the value to .env and reference it as ${{VAR}})")
    return out


SOCKET_PROXY = "socket-proxy"


def docker_socket_violations(doc: dict) -> list[str]:
    """Only a service named socket-proxy may bind the Docker daemon socket,
    and only read-only; everything else reaches Docker through it."""
    out = []
    for name, svc in ((doc or {}).get("services") or {}).items():
        for vol in (svc or {}).get("volumes") or []:
            if isinstance(vol, str):
                parts = vol.split(":")
                src, opts = parts[0], parts[2:] if len(parts) > 2 else []
                ro = "ro" in ",".join(opts).split(",")
            elif isinstance(vol, dict):
                src, ro = vol.get("source", ""), bool(vol.get("read_only"))
            else:
                continue
            if not src.endswith("docker.sock"):
                continue
            if name != SOCKET_PROXY:
                out.append(f"{name}: mounts {src} (go through a {SOCKET_PROXY} service)")
            elif not ro:
                out.append(f"{name}: mounts {src} read-write (add :ro)")
    return out


def _mapping(value) -> dict:
    """Compose environment/labels as a dict (they may be a list of K=V)."""
    if isinstance(value, dict):
        return {str(k): "" if v is None else str(v) for k, v in value.items()}
    out = {}
    for item in value or []:
        k, _, v = str(item).partition("=")
        out[k] = v
    return out


def autoheal_violations(autoheal: dict, stacks: dict[str, dict], never: dict[str, str]) -> list[str]:
    """On one host: no service named in `never` may be restarted by autoheal.

    `autoheal` is the host's autoheal compose doc, `stacks` maps each of the
    host's other stacks to its compose doc. willfarrell/autoheal restarts every
    unhealthy container when AUTOHEAL_CONTAINER_LABEL is "all", otherwise only
    containers labelled <label>=true (default label: autoheal)."""
    env = {}
    for svc in ((autoheal or {}).get("services") or {}).values():
        if "autoheal" in str((svc or {}).get("image", "")):
            env = _mapping((svc or {}).get("environment"))
    label = env.get("AUTOHEAL_CONTAINER_LABEL", "autoheal")
    out = []
    for stack, doc in sorted(stacks.items()):
        for name, svc in ((doc or {}).get("services") or {}).items():
            if name not in never:
                continue
            if label == "all":
                out.append(f"{stack}/{name}: autoheal watches every container on this host "
                           f"({never[name]}); set AUTOHEAL_CONTAINER_LABEL to a label")
            elif _mapping((svc or {}).get("labels")).get(label, "").lower() == "true":
                out.append(f"{stack}/{name}: labelled {label}=true ({never[name]})")
    return out
