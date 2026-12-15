#!/usr/bin/env bash
# Apply the tracked k3s app manifests, then verify the live cluster matches.
#
# Usage:
#   bash scripts/deploy-k8s.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

APPLY_MANIFESTS=(
  iac/kubernetes/namespaces/tools.yaml
  iac/kubernetes/storage/manyfold-data-pv.yaml
)
VERIFY_MANIFESTS=(
  iac/kubernetes/namespaces/tools.yaml
  iac/kubernetes/storage/manyfold-data-pv.yaml
  iac/kubernetes/apps/default.yaml
  iac/kubernetes/apps/tools.yaml
)
if [ -f iac/kubernetes/secrets.yaml ]; then
  APPLY_MANIFESTS+=(iac/kubernetes/secrets.yaml)
fi
APPLY_MANIFESTS+=(
  iac/kubernetes/apps/default.yaml
  iac/kubernetes/apps/tools.yaml
)

for f in "${APPLY_MANIFESTS[@]}"; do
  echo "== apply $f =="
  kubectl apply -f "$f"
done

echo "== verify =="
DRIFT=0
for f in "${VERIFY_MANIFESTS[@]}"; do
  if ! diff_out="$(kubectl diff -f "$f" 2>&1)"; then
    echo "DRIFT after apply: $f"
    printf '%s\n' "$diff_out"
    DRIFT=1
  else
    echo "OK: $f"
  fi
done

if [ "$DRIFT" -ne 0 ]; then
  exit 1
fi
