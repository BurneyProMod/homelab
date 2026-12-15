"""Compose rules used by scripts/check-policy.py.

env_example_violations(stack_dir): .env.example / tmpl.yml.example list every
variable the stack needs, with no credential values.

unguarded_binds(doc, prefixes): binds whose host source is under one of the
guarded mount prefixes (iac/docker/policy.yml guarded_mounts) but that would
let Docker create the source when it is missing (short syntax, or long
syntax without bind.create_host_path: false).
"""
from __future__ import annotations

import posixpath
import re
from pathlib import Path

import yaml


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


_CONFIG_CRED = re.compile(
    r"""^\s*["']?([A-Za-z0-9_.-]*(?:pass(?:word|wd)?|secret|token|api[_-]?key|private[_-]?key)[A-Za-z0-9_.-]*)["']?\s*[:=]\s*["']?([^"'\s#]+)""",
    re.I)
_CONFIG_SKIP = re.compile(r"\{\{|\$\{|^/|^[a-z]+://|^(true|false|null|none|always|on_create)$|_FILE$", re.I)


def config_file_credentials(stack_dir: Path) -> list[str]:
    """Credentials written into a stack's config files (the compose file has
    its own check). A secret belongs in the stack's .env or tmpl.yml, reached
    through ${VAR} or a .j2 template's stack_secrets; a literal one is
    published with the repo (an SNMP password was, until 2026-12-14)."""
    out = []
    for f in sorted(stack_dir.rglob("*")):
        if not f.is_file() or f.name in ("compose.yaml", "live-path") or f.name.endswith(".example"):
            continue
        try:
            lines = f.read_text().splitlines()
        except (UnicodeDecodeError, OSError):
            continue
        for n, line in enumerate(lines, 1):
            m = _CONFIG_CRED.match(line)
            if m and not _CONFIG_SKIP.search(m.group(2)) and not _CONFIG_SKIP.search(m.group(1)):
                out.append(f"{f.relative_to(stack_dir)}:{n}: {m.group(1)} is a literal "
                           "(put it in tmpl.yml and template the file, or ${VAR})")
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


_VAR = re.compile(r"(?<!\$)\$\{([A-Za-z_][A-Za-z0-9_]*)")
_TMPL_VAR = re.compile(r"stack_secrets(?:\.([A-Za-z_][A-Za-z0-9_]*)|\[['\"]([A-Za-z_][A-Za-z0-9_]*)['\"]\])")
_CRED = re.compile("|".join(CREDENTIAL_WORDS + ("PRESHARED", "_PASS$", "KEY_SEED", "MASTER_KEY")))
_PLACEHOLDER = re.compile(r"^$|^[\"']{2}$|<[^>]*>|change|replace|your|example|placeholder|xxx", re.I)


def _env_keys(text: str) -> dict[str, str]:
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.removeprefix("export ").split("=", 1)
        out[k.strip()] = v.strip()
    return out


def _yaml_secrets(text: str) -> dict[str, str] | None:
    """The mapping the deploy accepts (compose_stack: string names and values),
    or None."""
    try:
        doc = yaml.safe_load(text)
    except yaml.YAMLError:
        return None
    ok = isinstance(doc, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in doc.items())
    return doc if ok else None


def env_example_violations(stack_dir: Path) -> list[str]:
    """A stack documents every secret variable it needs, without values.

    .env.example lists each ${VAR} the compose file interpolates (and exists
    whenever it reads env_file .env); tmpl.yml.example lists each
    stack_secrets.X its *.j2 templates use. A credential-named key in either
    example is empty or an obvious placeholder.
    """
    compose = (stack_dir / "compose.yaml").read_text()
    doc = yaml.safe_load(compose) or {}
    uses_env_file = any(
        ".env" in ([f] if isinstance(f, str) else f or [])
        for f in ((s or {}).get("env_file") for s in (doc.get("services") or {}).values())
    )
    need = {".env.example": set(_VAR.findall(compose))}
    tmpl_vars = set()
    for j2 in stack_dir.rglob("*.j2"):
        tmpl_vars |= {a or b for a, b in _TMPL_VAR.findall(j2.read_text())}
    need["tmpl.yml.example"] = tmpl_vars
    out = []
    for name, keys in need.items():
        f = stack_dir / name
        required = keys or (name == ".env.example" and uses_env_file)
        if not f.exists():
            if required:
                out.append(f"{name} missing (needs {', '.join(sorted(keys)) or 'the env_file .env names'})")
            continue
        text = f.read_text()
        have = _yaml_secrets(text) if name.endswith(".yml.example") else _env_keys(text)
        if have is None:
            out.append(f'{name} must be a YAML mapping of names to quoted strings (NAME: "")')
            continue
        missing = sorted(keys - set(have))
        if missing:
            out.append(f"{name} lacks {', '.join(missing)}")
        for k, v in sorted(have.items()):
            if _CRED.search(k) and not _PLACEHOLDER.search(v):
                out.append(f"{name}: {k} has a value; leave it empty or a <placeholder>")
    return out
