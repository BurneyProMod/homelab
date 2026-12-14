"""k3s manifest rules used by scripts/check-policy.py.

rollout_violations(docs): a Deployment that mounts a ReadWriteOnce
PersistentVolumeClaim must use strategy Recreate. With RollingUpdate the new
pod is started while the old one still holds the volume, so on one node two
pods write the same files (SQLite, app state), and on another node the new
pod cannot attach the volume at all and the rollout hangs.
"""
from __future__ import annotations


def rollout_violations(docs: list[dict]) -> list[str]:
    rwo = set()
    for d in docs:
        if d and d.get("kind") == "PersistentVolumeClaim":
            modes = (d.get("spec") or {}).get("accessModes") or []
            if "ReadWriteOnce" in modes or "ReadWriteOncePod" in modes:
                m = d["metadata"]
                rwo.add((m.get("namespace", "default"), m["name"]))
    out = []
    for d in docs:
        if not d or d.get("kind") != "Deployment":
            continue
        m = d["metadata"]
        ns = m.get("namespace", "default")
        spec = d.get("spec") or {}
        claims = [
            v["persistentVolumeClaim"]["claimName"]
            for v in (spec.get("template", {}).get("spec", {}).get("volumes") or [])
            if v.get("persistentVolumeClaim")
        ]
        rwo_claims = [c for c in claims if (ns, c) in rwo]
        strategy = (spec.get("strategy") or {}).get("type", "RollingUpdate")
        if rwo_claims and strategy != "Recreate":
            out.append(f"{ns}/{m['name']}: mounts ReadWriteOnce {', '.join(rwo_claims)} "
                       f"but uses {strategy}; use strategy Recreate")
    return out
