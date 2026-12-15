#!/usr/bin/env bash
# scripts/k8s_policy.py: RWO volumes need strategy Recreate; live resources
# are matched to manifests by (group, kind, namespace, name).

policy() {
  RC=0
  python3 -c "
import sys, yaml; sys.path.insert(0, '$REPO_DIR/scripts')
from k8s_policy import rollout_violations
docs = list(yaml.safe_load_all(sys.stdin.read()))
print('\n'.join(rollout_violations(docs)))
" > "$SANDBOX/p.log" 2>&1 || RC=$?
}
DOCS='
kind: PersistentVolumeClaim
metadata: {name: rwo, namespace: ns}
spec: {accessModes: [ReadWriteOnce]}
---
kind: PersistentVolumeClaim
metadata: {name: rwx, namespace: ns}
spec: {accessModes: [ReadWriteMany]}
'
dep() { # name claim strategy
  printf -- '---\nkind: Deployment\nmetadata: {name: %s, namespace: ns}\nspec:\n  %s\n  template:\n    spec:\n      volumes: [{name: v, persistentVolumeClaim: {claimName: %s}}]\n' \
    "$1" "${3:+strategy: {type: $3\}}" "$2"
}

test_rolling_update_on_rwo_is_flagged() {
  { echo "$DOCS"; dep a rwo RollingUpdate; dep b rwo ""; } > "$SANDBOX/m.yaml"
  policy < "$SANDBOX/m.yaml"
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/p.log" "ns/a: mounts ReadWriteOnce rwo but uses RollingUpdate"
  assert_file_contains "$SANDBOX/p.log" "ns/b: mounts ReadWriteOnce rwo but uses RollingUpdate"
}

test_recreate_rwx_and_other_namespaces_pass() {
  { echo "$DOCS"; dep a rwo Recreate; dep b rwx RollingUpdate
    printf -- '---\nkind: Deployment\nmetadata: {name: c, namespace: other}\nspec:\n  template:\n    spec:\n      volumes: [{name: v, persistentVolumeClaim: {claimName: rwo}}]\n'; } > "$SANDBOX/m.yaml"
  policy < "$SANDBOX/m.yaml"
  assert_eq "$RC" 0
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_repo_manifests_pass() {
  RC=0
  python3 -c "
import sys, yaml, pathlib; sys.path.insert(0, '$REPO_DIR/scripts')
from k8s_policy import rollout_violations
docs = [d for f in sorted(pathlib.Path('$REPO_DIR/iac/kubernetes').rglob('*.yaml')) if f.name != 'secrets.yaml' for d in yaml.safe_load_all(f.read_text()) if d]
v = rollout_violations(docs); print(v); sys.exit(1 if v else 0)" > "$SANDBOX/p.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "$(cat "$SANDBOX/p.log")"
}

untracked_of() { # live JSON items on stdin, manifests dir $1
  python3 -c "
import json, sys; from pathlib import Path; sys.path.insert(0, '$REPO_DIR/scripts')
from k8s_policy import tracked_docs, untracked
print('\n'.join(untracked(json.load(sys.stdin), tracked_docs(Path('$1')), ('kube-system',))))
" > "$SANDBOX/p.log" 2>&1
}

test_live_resources_match_by_identity_not_by_any_name_line() {
  mkdir -p "$SANDBOX/k/apps"
  cat > "$SANDBOX/k/apps/a.yaml" <<'EOF2'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: tools}
spec:
  template:
    spec:
      containers: [{name: worker}]
---
apiVersion: v1
kind: Service
metadata: {name: web}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: web, namespace: tools}
EOF2
  cat > "$SANDBOX/k/secrets.example.yaml" <<'EOF2'
apiVersion: apps/v1
kind: Deployment
metadata: {name: example-only, namespace: tools}
EOF2
  cat > "$SANDBOX/live.json" <<'EOF2'
[
 {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "web", "namespace": "tools"}},
 {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "web", "namespace": "default"}},
 {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"name": "web", "namespace": "tools"}},
 {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "worker", "namespace": "tools"}},
 {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "web", "namespace": "other"}},
 {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "web", "namespace": "tools"}},
 {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "example-only", "namespace": "tools"}},
 {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "svclb", "namespace": "kube-system"}},
 {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "kubernetes", "namespace": "default"}}
]
EOF2
  untracked_of "$SANDBOX/k" < "$SANDBOX/live.json"
  # container name, other namespace, other kind, example secrets: all untracked
  assert_eq "$(tr '\n' '|' < "$SANDBOX/p.log")" \
    "Deployment tools/worker|Deployment other/web|Service tools/web|Deployment tools/example-only|"
}

test_api_group_is_part_of_the_identity() {
  mkdir -p "$SANDBOX/k"
  printf 'apiVersion: extensions/v1beta1\nkind: Ingress\nmetadata: {name: web, namespace: tools}\n' > "$SANDBOX/k/a.yaml"
  echo '[{"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"name": "web", "namespace": "tools"}}]' |
    untracked_of "$SANDBOX/k"
  assert_eq "$(cat "$SANDBOX/p.log")" "Ingress tools/web"
}

test_manifest_shape_is_checked_offline() {
  python3 - > "$SANDBOX/p.log" 2>&1 <<EOF2
import sys
sys.path.insert(0, '$REPO_DIR/scripts')
from k8s_policy import manifest_violations, tracked_docs
from pathlib import Path
print('\n'.join(manifest_violations([
    ['a', 'list'],
    {'apiVersion': 'v1', 'kind': 'ConfigMap', 'metadata': {}},
    {'kind': 'Service', 'metadata': {'name': 's'}},
    {'apiVersion': 'v1', 'kind': 'Namespace', 'metadata': {'name': 'ok'}},
])))
print('repo:', manifest_violations(tracked_docs(Path('$REPO_DIR/iac/kubernetes'))))
EOF2
  assert_file_contains "$SANDBOX/p.log" "document 0: not a mapping"
  assert_file_contains "$SANDBOX/p.log" "ConfigMap 1: missing metadata.name"
  assert_file_contains "$SANDBOX/p.log" "Service s: missing apiVersion"
  assert_file_lacks "$SANDBOX/p.log" "Namespace ok"
  assert_file_contains "$SANDBOX/p.log" "repo: []"
}
