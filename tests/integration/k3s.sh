#!/usr/bin/env bash
# Integration test: scripts/k3s_maintenance.py and the Ansible lease tasks
# against a real, throwaway k3s (the homelab's version) in Docker. Checks the
# behaviour the offline fake (tests/fixtures/fake-kube.py) copies: atomic JSON
# patches with "test", resourceVersion preconditions, lease create/replace.
#
#   make integration-test        (needs Docker that can run a privileged
#                                 container, and network to pull images once)
#
# Nothing here touches the homelab: the cluster lives and dies in a container
# named homelab-k3s-it-<pid>. Exit 0 all passed, 1 a check failed, 2 setup failed.
set -euo pipefail

cd "$(dirname "$0")/../.."
REPO_DIR="$PWD"
IMAGE="rancher/k3s:v1.36.1-k3s1@sha256:08fdebd14db9ab7d5ea821d5bfa95d02341a6ef886842fcc8d9dfd0e9fa9e0cd"
NAME="homelab-k3s-it-$$"
WORK="$(mktemp -d)"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

pass=0 failed=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { failed=$((failed + 1)); echo "FAIL $*"; }
check() { # description, then a command that must succeed
  local d="$1"; shift
  if "$@" > "$WORK/check.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/     /' "$WORK/check.out"; fi
}

# kubectl into the container; k3s_maintenance.py gets it as --kubectl.
cat > "$WORK/kubectl" <<EOF
#!/bin/sh
exec docker exec -i $NAME kubectl "\$@"
EOF
chmod +x "$WORK/kubectl"
K="$WORK/kubectl"
km() { python3 scripts/k3s_maintenance.py --kubectl "$K" --wait "${WAIT:-90}" --poll 1 "$@"; }
replicas() { $K -n "$1" get "$2" "$3" -o jsonpath='{.spec.replicas}'; }
mark_of() { $K -n "$1" get "$2" "$3" -o jsonpath='{.metadata.annotations.homelab\.burney\.network/backup-replicas}'; }

echo "== starting k3s ($IMAGE) =="
docker run -d --name "$NAME" --privileged --tmpfs /run --tmpfs /var/run "$IMAGE" \
  server --disable=traefik,metrics-server >/dev/null || exit 2
for _ in $(seq 1 90); do $K get --raw /readyz >/dev/null 2>&1 && break; sleep 2; done
$K get --raw /readyz >/dev/null 2>&1 || { echo "k3s did not become ready" >&2; exit 2; }
for _ in $(seq 1 60); do $K get sa default >/dev/null 2>&1 && break; sleep 2; done

$K create namespace tools >/dev/null
$K apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: web-data, namespace: default}
spec: {accessModes: [ReadWriteOnce], storageClassName: local-path, resources: {requests: {storage: 1Mi}}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: default}
spec:
  replicas: 2
  strategy: {type: Recreate}
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers: [{name: c, image: "registry.k8s.io/pause:3.10", volumeMounts: [{name: d, mountPath: /d}]}]
      volumes: [{name: d, persistentVolumeClaim: {claimName: web-data}}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: idle, namespace: default}
spec:
  replicas: 0
  selector: {matchLabels: {app: idle}}
  template:
    metadata: {labels: {app: idle}}
    spec: {containers: [{name: c, image: "registry.k8s.io/pause:3.10"}]}
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: sync, namespace: tools}
spec:
  schedule: "0 3 * * *"
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          containers: [{name: c, image: "registry.k8s.io/pause:3.10"}]
EOF
$K -n default rollout status deploy/web --timeout=180s >/dev/null || { echo "web never became ready" >&2; exit 2; }

echo "== quiesce / restore =="
check "quiesce succeeds" km --namespaces default,tools quiesce
check "web scaled to 0 and marked with 2" test "$(replicas default deploy web)/$(mark_of default deploy web)" = "0/2"
check "workload already at 0 is not marked" test -z "$(mark_of default deploy idle)"
check "cronjob suspended" test "$($K -n tools get cronjob sync -o jsonpath='{.spec.suspend}')" = true
check "no pod mounts a PVC" test -z "$($K -n default get pods -o jsonpath='{.items[*].metadata.name}')"
# A separate process restores, as a later run would after this one died.
check "restore succeeds" km --namespaces default,tools restore
check "web back to 2, unmarked" test "$(replicas default deploy web)/$(mark_of default deploy web)" = "2/"
check "cronjob resumed" test "$($K -n tools get cronjob sync -o jsonpath='{.spec.suspend}')" = false
check "nothing pending" km --namespaces default,tools pending

echo "== someone changes the count during the window =="
km quiesce >/dev/null
$K -n default scale deploy web --replicas=5 >/dev/null
rc=0; km restore > "$WORK/r.out" 2>&1 || rc=$?
check "restore reports it (exit 1)" test "$rc" = 1
check "message names the change" grep -q "replicas changed to 5 during the backup" "$WORK/r.out"
check "their count is kept" test "$(replicas default deploy web)" = 5
check "the mark is kept for a person" test "$(mark_of default deploy web)" = 2
rc=0; km quiesce > "$WORK/q.out" 2>&1 || rc=$?
check "quiesce refuses on top of it (exit 3)" test "$rc" = 3
$K -n default annotate deploy web homelab.burney.network/backup-replicas- >/dev/null
$K -n default scale deploy web --replicas=2 >/dev/null

echo "== stale resourceVersion is refused by the API =="
rv="$($K -n default get deploy web -o jsonpath='{.metadata.resourceVersion}')"
$K -n default annotate deploy web example=1 >/dev/null
rc=0
printf '[{"op":"test","path":"/metadata/resourceVersion","value":"%s"},{"op":"replace","path":"/spec/replicas","value":0}]' "$rv" \
  | $K -n default patch deployment web --type=json --patch-file=/dev/stdin >/dev/null 2>&1 || rc=$?
check "patch with an old resourceVersion fails" test "$rc" -ne 0
check "and changes nothing" test "$(replicas default deploy web)" = 2

echo "== a pod mounting a PVC that is not ours blocks the copy =="
$K -n default rollout status deploy/web --timeout=180s >/dev/null
$K apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: bare-data, namespace: default}
spec: {accessModes: [ReadWriteOnce], storageClassName: local-path, resources: {requests: {storage: 1Mi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: bare, namespace: default}
spec:
  containers: [{name: c, image: "registry.k8s.io/pause:3.10", volumeMounts: [{name: d, mountPath: /d}]}]
  volumes: [{name: d, persistentVolumeClaim: {claimName: bare-data}}]
EOF
$K -n default wait pod/bare --for=condition=Ready --timeout=180s >/dev/null
rc=0; WAIT=5 km quiesce > "$WORK/q.out" 2>&1 || rc=$?
check "quiesce is not safe (exit 1)" test "$rc" = 1
check "and names the pod" grep -q "default/bare" "$WORK/q.out"
check "web restored by the undo" test "$(replicas default deploy web)/$(mark_of default deploy web)" = "2/"
$K -n default delete pod bare --wait=false >/dev/null

echo "== lease =="
check "backup takes the lease" km lease-acquire backup@it
rc=0; WAIT=0 km lease-acquire deploy@it > "$WORK/l.out" 2>&1 || rc=$?
check "deploy is refused with 75" test "$rc" = 75
check "and told who holds it" grep -q "held by 'backup@it'" "$WORK/l.out"

cat > "$WORK/lease.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars: {k3s_kubectl: "$K"}
  tasks:
    - ansible.builtin.include_role: {name: k3s_node_maintenance, tasks_from: lease}
      vars: {k3s_lease_action: "{{ action }}", k3s_lease_holder: update@it}
EOF
printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' "$(command -v python3)" > "$WORK/hosts.ini"
play() { ANSIBLE_ROLES_PATH="$REPO_DIR/iac/ansible/roles" ANSIBLE_LOCALHOST_WARNING=False \
  "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" -i "$WORK/hosts.ini" "$WORK/lease.yml" -e "action=$1"; }
rc=0; play take > "$WORK/a.out" 2>&1 || rc=$?
check "playbook stops while the backup holds the lease" test "$rc" -ne 0
check "and names the holder" grep -q "held by backup@it" "$WORK/a.out"
check "backup gives it back" km lease-release backup@it
check "playbook takes it" play take
check "backup is now refused" sh -c "! WAIT=0 python3 scripts/k3s_maintenance.py --kubectl '$K' --wait 0 lease-acquire backup@it"
check "playbook gives it back" play give
check "lease is gone" sh -c "! '$K' -n kube-system get lease homelab-maintenance"

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ]
