#!/usr/bin/env bash
# Collect read-only live state from every host into audit/<date>/raw/.
# Usage: bash scripts/audit/collect.sh [outdir]
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
OUT=${1:-audit/$(date +%F)/raw}
mkdir -p "$OUT"
P=scripts/audit/probe-host.sh
SSH="ssh -o BatchMode=yes -o ConnectTimeout=8"
# Hosts probed over SSH: physical hosts (those without `audit: false`) and the
# k3s VMs, from the inventory.
HOSTS="$(python3 -c '
import yaml
d = yaml.safe_load(open("inventory/hosts.yml"))
print(*[h["id"] for h in d["physical_hosts"] if h.get("audit", True)],
      *[g["name"] for g in d["guests"]["vm"] if g.get("role") == "k3s"])')" || exit 1

run(){ # name, command...
  local name=$1; shift
  if timeout 180 "$@" >"$OUT/$name.txt" 2>"$OUT/$name.err"; then echo "ok   $name"; else echo "FAIL $name (see $OUT/$name.err)"; fi
}

run pve-cluster bash -c "$SSH pve-core bash -s < scripts/audit/probe-pve.sh"
run burndev bash "$P"
for h in $HOSTS; do run "$h" bash -c "$SSH $h bash -s < $P" & done
# LXCs: probe through pct exec on their node (running ones only).
python3 - "$OUT/pve-cluster.txt" <<'PY' > "$OUT/.lxcs"
import json,sys,re
txt=open(sys.argv[1]).read()
m=re.search(r'^### resources\n(.*?)\n###',txt,re.S|re.M)
for r in json.loads(m.group(1)):
    if r.get("type")=="lxc" and r.get("status")=="running":
        print(r["vmid"], r["node"], r["name"])
PY
while read -r id node name; do
  run "ct$id-$name" bash -c "$SSH $node 'pct exec $id -- bash -s' < $P" &
done < "$OUT/.lxcs"
wait
# Kubernetes (read-only), only against the pinned cluster.
# shellcheck source=scripts/lib-context.sh
source scripts/lib-context.sh
if require_k3s_context; then
run k8s-workloads kubectl --context "$K3S_CONTEXT" get deploy,sts,ds,svc,pvc,ingress,cronjob -A -o json
run k8s-pv kubectl --context "$K3S_CONTEXT" get pv -o json
kubectl --context "$K3S_CONTEXT" diff -f iac/kubernetes/namespaces -f iac/kubernetes/storage -f iac/kubernetes/apps >"$OUT/k8s-diff.txt" 2>&1; echo "k8s diff exit=$? (0 clean, 1 drift, >1 error)" | tee "$OUT/k8s-diff.rc"
else
  echo "FAIL k8s (cluster identity check failed; skipped)"
  exit 2  # Do not compare a previous run's Kubernetes evidence.
fi
echo "Raw state in $OUT"
