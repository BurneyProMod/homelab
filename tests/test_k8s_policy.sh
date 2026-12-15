#!/usr/bin/env bash
# scripts/k8s_policy.py: RWO volumes need strategy Recreate.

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
