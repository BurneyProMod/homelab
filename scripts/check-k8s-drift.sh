#!/usr/bin/env bash
# Compare the tracked k3s app manifests against the live cluster.
# Exit 0 if no drift, exit 1 if differences are found.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
# shellcheck source=scripts/lib-context.sh
source scripts/lib-context.sh
require_k3s_context || exit 1
DRIFT=0

MANIFESTS=(
  iac/kubernetes/namespaces/tools.yaml
  iac/kubernetes/storage/manyfold-data-pv.yaml
  iac/kubernetes/apps/default.yaml
  iac/kubernetes/apps/tools.yaml
)

echo "== Checking k3s app manifests =="
for f in "${MANIFESTS[@]}"; do
  if diff_out="$(kc diff -f "$f" 2>&1)"; then
    echo "OK: $f"
  else
    echo "DRIFT: $f"
    printf '%s\n' "$diff_out"
    DRIFT=1
  fi
done

# Verify that the live secrets referenced by the workloads still exist and
# carry the expected keys. Secret values are never printed or compared.
check_secret() {
  local ns="$1" name="$2"; shift 2
  if ! kc get secret "$name" -n "$ns" >/dev/null 2>&1; then
    echo "DRIFT: secret $ns/$name missing"
    DRIFT=1
    return
  fi
  local key value
  for key in "$@"; do
    value="$(kc get secret "$name" -n "$ns" -o jsonpath="{.data.$key}" 2>/dev/null || true)"
    if [ -z "$value" ]; then
      echo "DRIFT: secret $ns/$name missing key $key"
      DRIFT=1
    fi
  done
  echo "OK: secret $ns/$name"
}

check_secret default homarr-secret AUTH_OIDC_CLIENT_SECRET SECRET_ENCRYPTION_KEY
check_secret default homebox-secret HBOX_AUTH_API_KEY_PEPPER
check_secret default manyfold-secret SECRET_KEY_BASE
check_secret tools code-server-secret PASSWORD SUDO_PASSWORD
check_secret tools kanboard-secret KANBOARD_LDAP_PASSWORD

if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for k3s app manifests."
else
  echo "Drift detected. Run: bash scripts/deploy-k8s.sh"
  exit 1
fi
