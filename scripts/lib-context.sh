#!/usr/bin/env bash
# Shared guard: kubectl may only talk to the pinned homelab k3s cluster.
#
#   source scripts/lib-context.sh
#   require_k3s_context || exit 1
#   kc get pods -A          # kubectl --context "$K3S_CONTEXT" ...
#
# The context is chosen by name (inventory/network.yml k3s_cluster.context, or
# HOMELAB_K3S_CONTEXT), never taken from `current-context`. It is accepted
# only if:
#   - its server is one of k3s_cluster.api_servers,
#   - TLS verification is on and its CA's SHA-256 matches k3s_cluster.ca_sha256,
#   - the live kube-system namespace UID matches k3s_cluster.kube_system_uid.
# Every later call must go through kc(), so a context switch in another shell
# cannot redirect it.

K3S_CONTEXT=""

# Apply prerequisites before secrets, then apps. Never diff secrets.
K3S_BASE=(iac/kubernetes/namespaces/tools.yaml iac/kubernetes/namespaces/logging.yaml
          iac/kubernetes/storage/manyfold-data-pv.yaml)
K3S_APPS=(iac/kubernetes/apps/default.yaml iac/kubernetes/apps/tools.yaml
          iac/kubernetes/apps/logging.yaml)

diff_manifests() {
  local f output rc result=0
  for f in "${K3S_BASE[@]}" "${K3S_APPS[@]}"; do
    rc=0
    output="$(kc diff -f "$f" 2>&1)" || rc=$?
    case "$rc" in
      0) echo "OK: $f"; continue ;;
      1) echo "DRIFT: $f"; if (( result == 0 )); then result=1; fi ;;
      *) echo "ERROR: kubectl diff $f failed (exit $rc)"; result=2 ;;
    esac
    printf '%s\n' "$output"
  done
  return "$result"
}

_k3s_pins() {
  python3 - "${HOMELAB_NETWORK_YML:-$(dirname "${BASH_SOURCE[0]}")/../inventory/network.yml}" <<'PY'
import sys, yaml
c = (yaml.safe_load(open(sys.argv[1])) or {}).get("k3s_cluster") or {}
need = ("context", "api_servers", "ca_sha256", "kube_system_uid")
missing = [k for k in need if not c.get(k)]
if missing:
    sys.exit(f"inventory k3s_cluster lacks: {', '.join(missing)}")
print(c["context"]); print(" ".join(c["api_servers"]))
print(c["ca_sha256"].upper()); print(c["kube_system_uid"])
PY
}

# Check the kubeconfig entry for context $1 against the pins; print its server.
_k3s_check_kubeconfig() {
  kubectl config view --raw --minify --context "$1" -o json 2>/dev/null |
    python3 -c '
import base64, hashlib, json, ssl, sys
want_servers, want_ca = sys.argv[1].split(), sys.argv[2]
try:
    cl = json.load(sys.stdin)["clusters"][0]["cluster"]
except Exception:
    sys.exit("context not found in kubeconfig")
server = cl.get("server") or "<none>"
if server not in want_servers:
    sys.exit(f"server {server} is not a pinned k3s API server")
if cl.get("insecure-skip-tls-verify"):
    sys.exit("insecure-skip-tls-verify is set; refusing")
if cl.get("certificate-authority-data"):
    pem = base64.b64decode(cl["certificate-authority-data"]).decode()
elif cl.get("certificate-authority"):
    pem = open(cl["certificate-authority"]).read()
else:
    sys.exit("no cluster CA in kubeconfig")
der = ssl.PEM_cert_to_DER_cert(pem.split("-----END CERTIFICATE-----")[0] + "-----END CERTIFICATE-----\n")
fp = ":".join(f"{b:02X}" for b in hashlib.sha256(der).digest())
if fp != want_ca:
    sys.exit(f"cluster CA {fp} does not match the pinned CA")
print(server)
' "$2" "$3"
}

require_k3s_context() {
  if ! command -v kubectl >/dev/null 2>&1; then
    echo "ERROR: kubectl not found in PATH." >&2
    return 1
  fi
  local pins ctx servers ca uid server live_uid
  pins="$(_k3s_pins)" || { echo "ERROR: cannot read k3s_cluster pins." >&2; return 1; }
  { read -r ctx; read -r servers; read -r ca; read -r uid; } <<< "$pins"
  ctx="${HOMELAB_K3S_CONTEXT:-$ctx}"

  if ! server="$(_k3s_check_kubeconfig "$ctx" "$servers" "$ca" 2>&1)"; then
    echo "ERROR: kubectl context '$ctx': $server. Aborting." >&2
    return 1
  fi
  if ! live_uid="$(kubectl --context "$ctx" get namespace kube-system -o 'jsonpath={.metadata.uid}' 2>/dev/null)"; then
    echo "ERROR: kubectl context '$ctx' ($server): cluster unreachable. Aborting." >&2
    return 1
  fi
  if [ "$live_uid" != "$uid" ]; then
    echo "ERROR: kubectl context '$ctx' ($server): kube-system UID '${live_uid:-<none>}' is not the pinned homelab cluster. Aborting." >&2
    return 1
  fi
  K3S_CONTEXT="$ctx"
  echo "kubectl context OK: $ctx ($server, CA and cluster UID match)"
}

kc() {
  [ -n "$K3S_CONTEXT" ] || { echo "ERROR: kc called before require_k3s_context" >&2; return 1; }
  kubectl --context "$K3S_CONTEXT" "$@"
}
