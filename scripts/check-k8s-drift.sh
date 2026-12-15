#!/usr/bin/env bash
# Compare the tracked k3s app manifests against the live cluster.
# Exit 0 if no drift, 1 if differences are found, 2 if the cluster could not
# be checked (wrong context, API or kubectl error): drift then unknown.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
# shellcheck source=scripts/lib-context.sh
source scripts/lib-context.sh
require_k3s_context || exit 2
result=0
diff_manifests || result=$?

# Verify that the live secrets referenced by the workloads still exist and
# carry the expected keys. Secret values are never printed or compared.
check_secret() {
  local ns="$1" name="$2"; shift 2
  local out key missing=0
  # Ask kubectl for names of nonempty keys only, in a single API call.
  local template='{{range $key, $value := .data}}{{if $value}}{{println $key}}{{end}}{{end}}'
  if ! out="$(kc get secret "$name" -n "$ns" -o go-template="$template" 2>&1)"; then
    if grep -q NotFound <<< "$out"; then
      echo "DRIFT: secret $ns/$name missing"
      if (( result == 0 )); then result=1; fi
    else
      echo "ERROR: cannot read secret $ns/$name: $out"
      result=2
    fi
    return
  fi
  for key in "$@"; do
    if ! grep -Fxq "$key" <<< "$out"; then
      echo "DRIFT: secret $ns/$name missing key $key"
      missing=1
    fi
  done
  if (( !missing )); then
    echo "OK: secret $ns/$name"
  elif (( result == 0 )); then
    result=1
  fi
}

check_secret default homarr-secret AUTH_OIDC_CLIENT_SECRET SECRET_ENCRYPTION_KEY
check_secret default homebox-secret HBOX_AUTH_API_KEY_PEPPER
check_secret default manyfold-secret SECRET_KEY_BASE
check_secret tools code-server-secret PASSWORD SUDO_PASSWORD

exit "$result"
