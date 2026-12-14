#!/usr/bin/env bash
# Apply the tracked k3s app manifests, then verify the live cluster matches.
#
# Usage:
#   bash scripts/deploy-k8s.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
# shellcheck source=scripts/lib-context.sh
source scripts/lib-context.sh
require_k3s_context || exit 1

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
  kc apply -f "$f"
done

echo "== verify =="
DRIFT=0
for f in "${VERIFY_MANIFESTS[@]}"; do
  if ! diff_out="$(kc diff -f "$f" 2>&1)"; then
    echo "DRIFT after apply: $f"
    printf '%s\n' "$diff_out"
    DRIFT=1
  else
    echo "OK: $f"
  fi
done

# Health: every Deployment/StatefulSet in the app manifests must finish its
# rollout (new pods ready). Kubernetes keeps the old ReplicaSet serving while
# a Deployment's new pods are not ready; roll back by hand with
#   kubectl --context <ctx> -n <ns> rollout undo <kind>/<name>
echo "== rollout =="
ROLLOUT_TIMEOUT="${K8S_ROLLOUT_TIMEOUT:-180s}"
while read -r ns kind name; do
  if kc -n "$ns" rollout status "$kind/$name" --timeout="$ROLLOUT_TIMEOUT" >/dev/null 2>&1; then
    echo "OK: $ns $kind/$name"
  else
    echo "NOT READY: $ns $kind/$name (kubectl --context $K3S_CONTEXT -n $ns rollout status $kind/$name)"
    DRIFT=1
  fi
done < <(python3 - iac/kubernetes/apps/default.yaml iac/kubernetes/apps/tools.yaml <<'PY'
import sys, yaml
for path in sys.argv[1:]:
    for doc in yaml.safe_load_all(open(path)):
        if doc and doc.get("kind") in ("Deployment", "StatefulSet"):
            m = doc["metadata"]
            print(m.get("namespace", "default"), doc["kind"].lower(), m["name"])
PY
)

if [ "$DRIFT" -ne 0 ]; then
  exit 1
fi
