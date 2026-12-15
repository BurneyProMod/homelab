"""k3s manifest rules used by scripts/check-policy.py.

rollout_violations(docs): a Deployment that mounts a ReadWriteOnce
PersistentVolumeClaim must use strategy Recreate. With RollingUpdate the new
pod is started while the old one still holds the volume, so on one node two
pods write the same files (SQLite, app state), and on another node the new
pod cannot attach the volume at all and the rollout hangs.

tracked_docs(root) / untracked(live_items, docs): which live resources have
no manifest in iac/kubernetes, matched on (API group, kind, namespace, name),
used by scripts/audit/compare.py.
"""
from __future__ import annotations

from pathlib import Path

import yaml

# Kinds without a namespace; any other kind with no metadata.namespace in a
# manifest is applied to "default".
CLUSTER_SCOPED = {
    "Namespace", "PersistentVolume", "StorageClass", "ClusterRole",
    "ClusterRoleBinding", "CustomResourceDefinition", "IngressClass",
    "PriorityClass", "Node",
}
# Not manifests of what runs: the real secrets (untracked) and their example.
NOT_MANIFESTS = {"secrets.yaml", "secrets.example.yaml"}


def resource_id(doc: dict) -> tuple[str, str, str, str]:
    """(API group, kind, namespace, name); core group is ""."""
    kind = doc.get("kind", "")
    meta = doc.get("metadata") or {}
    ns = "" if kind in CLUSTER_SCOPED else (meta.get("namespace") or "default")
    group = str(doc.get("apiVersion", "")).rpartition("/")[0]
    return group, kind, ns, meta.get("name", "")


def tracked_docs(root: Path) -> list[dict]:
    """Every manifest document under root (iac/kubernetes), secrets excluded."""
    return [d for f in sorted(root.rglob("*.yaml")) if f.name not in NOT_MANIFESTS
            for d in yaml.safe_load_all(f.read_text()) if isinstance(d, dict)]


def untracked(live_items: list[dict], docs: list[dict],
              skip_namespaces: tuple[str, ...] = ()) -> list[str]:
    """Live resources with no manifest of the same identity, as "Kind ns/name"."""
    ids = set()
    for d in docs:
        if d.get("kind") == "List":
            ids |= {resource_id(i) for i in d.get("items") or []}
        else:
            ids.add(resource_id(d))
    out = []
    for item in live_items:
        group, kind, ns, name = resource_id(item)
        if ns in skip_namespaces or (kind, ns, name) == ("Service", "default", "kubernetes"):
            continue
        if (group, kind, ns, name) not in ids:
            out.append(f"{kind} {ns}/{name}")
    return out


def manifest_violations(docs: list) -> list[str]:
    """Documents kubectl would reject before contacting the cluster: not a
    mapping, or missing apiVersion, kind or metadata.name."""
    out = []
    for i, d in enumerate(docs):
        if not isinstance(d, dict):
            out.append(f"document {i}: not a mapping")
            continue
        name = (d.get("metadata") or {}).get("name")
        missing = [k for k, v in (("apiVersion", d.get("apiVersion")), ("kind", d.get("kind")),
                                  ("metadata.name", name)) if not v]
        if missing:
            out.append(f"{d.get('kind') or 'document'} {name or i}: missing {', '.join(missing)}")
    return out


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
