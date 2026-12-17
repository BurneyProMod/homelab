# Kubernetes manifests

Tracked desired state for the k3s application workloads.

## Contents

- `namespaces/tools.yaml` — `tools` namespace (`default` is built in).
- `namespaces/logging.yaml` — namespace for centralized application log shipping.
- `storage/manyfold-data-pv.yaml` — static NFS PV for Manyfold models.
- `apps/default.yaml` — changedetection, Homarr, Homebox, Manyfold, and their
  services, config map, and PVCs.
- `apps/tools.yaml` — code-server, Kanboard, Omni-Tools, Trilium, and their
  services, config maps, and PVCs.
- `apps/logging.yaml` — Fluent Bit DaemonSet shipping pod logs to CT 115 as
  RFC5424 syslog with namespace, pod, and container metadata.
- `secrets.example.yaml` — secret key template. Do not apply directly.

## Deploy and verify

```bash
bash scripts/deploy-k8s.sh
bash scripts/check-k8s-drift.sh
```

`deploy-k8s.sh` applies the namespace, storage, and app manifests, plus
`secrets.yaml` if it exists, then verifies with `kubectl diff`.

## Secrets

Real secret values are not tracked. Copy `secrets.example.yaml` to
`iac/kubernetes/secrets.yaml` (git-ignored), fill in the values, and rerun the
deploy script when rebuilding the cluster.

## Scope

- `kube-system` and `kube-state-metrics` are managed by k3s/the existing
  installer and are not tracked here.
- PVCs use `local-path` and remain node-pinned. The Manyfold models PVC is
  backed by a static NFS PV.
