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
