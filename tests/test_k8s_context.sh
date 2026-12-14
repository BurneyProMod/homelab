#!/usr/bin/env bash
# scripts/lib-context.sh: kubectl only ever reaches the pinned cluster.

PIN_UID=11111111-2222-3333-4444-555555555555

# Throwaway CAs (keys discarded) and pins, made per test in the sandbox.
CA() {
  local f="$SANDBOX/$1-ca.crt"
  [ -f "$f" ] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout /dev/null -subj "/CN=homelab-test-$1-ca" -days 1 -out "$f" 2>/dev/null
  echo "$f"
}
pins() {
  cat > "$SANDBOX/network.yml" <<YML
k3s_cluster:
  context: homelab
  api_servers: [https://192.0.2.70:6443, https://192.0.2.71:6443]
  ca_sha256: "$(openssl x509 -in "$(CA trusted)" -noout -fingerprint -sha256 | cut -d= -f2)"
  kube_system_uid: $PIN_UID
YML
  export HOMELAB_NETWORK_YML="$SANDBOX/network.yml"
}

# kubeconfig CTX SERVER CA_FILE [extra json fields]
kubeconfig() {
  [ -n "${HOMELAB_NETWORK_YML:-}" ] || pins
  mkdir -p "$SANDBOX/kubeconfig"
  python3 - "$SANDBOX/kubeconfig/$1.json" "$2" "$3" "${4:-}" <<'PY'
import base64, json, sys
out, server, ca, extra = sys.argv[1:]
cl = {"server": server, "certificate-authority-data": base64.b64encode(open(ca, "rb").read()).decode()}
if extra:
    cl.update(json.loads(extra))
json.dump({"clusters": [{"name": "x", "cluster": cl}]}, open(out, "w"))
PY
}
live_uid() { printf '%s' "$2" > "$SANDBOX/kubeconfig/$1.uid"; }
guard() {
  RC=0
  \
    bash -c "source '$REPO_DIR/scripts/lib-context.sh'; require_k3s_context && kc get pods" \
    > "$SANDBOX/g.log" 2>&1 || RC=$?
}

test_accepts_the_pinned_cluster_and_uses_its_context() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  guard
  assert_eq "$RC" 0 "$(cat "$SANDBOX/g.log")"
  assert_file_contains "$FAKE_LOG" "kubectl --context homelab get pods"
}

test_ignores_current_context() {
  # Only the pinned name is ever looked up; current-context is never read.
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  guard
  assert_file_lacks "$FAKE_LOG" "current-context"
  assert_eq "$(grep -c -- '--context homelab' "$FAKE_LOG")" 3
}

test_rejects_missing_context() {
  pins
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "context not found in kubeconfig"
  assert_file_lacks "$FAKE_LOG" "get pods"
}

test_rejects_unpinned_server() {
  kubeconfig homelab https://127.0.0.1:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "is not a pinned k3s API server"
}

test_rejects_wrong_ca() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA impostor)"
  live_uid homelab "$PIN_UID"
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "does not match the pinned CA"
  assert_file_lacks "$FAKE_LOG" "get namespace"
}

test_rejects_skip_tls_verify() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)" '{"insecure-skip-tls-verify": true}'
  live_uid homelab "$PIN_UID"
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "insecure-skip-tls-verify"
}

test_rejects_other_cluster_uid() {
  kubeconfig homelab https://192.0.2.71:6443 "$(CA trusted)"
  live_uid homelab 99999999-0000-0000-0000-000000000000
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "is not the pinned homelab cluster"
  assert_file_lacks "$FAKE_LOG" "get pods"
}

test_rejects_unreachable_cluster() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  guard
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "cluster unreachable"
}

test_override_context_is_checked_too() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  kubeconfig other https://192.0.2.70:6443 "$(CA impostor)"
  live_uid homelab "$PIN_UID"
  RC=0
  HOMELAB_K3S_CONTEXT=other \
    bash -c "source '$REPO_DIR/scripts/lib-context.sh'; require_k3s_context" > "$SANDBOX/g.log" 2>&1 || RC=$?
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/g.log" "context 'other'"
}

test_deploy_and_drift_scripts_refuse_before_any_kubectl_write() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA impostor)"
  for s in deploy-k8s.sh check-k8s-drift.sh; do
    RC=0
    HOMELAB_K3S_CONTEXT=homelab \
      bash "$REPO_DIR/scripts/$s" > "$SANDBOX/s.log" 2>&1 || RC=$?
    assert_eq "$RC" 1 "$s"
  done
  assert_file_lacks "$FAKE_LOG" " apply "
  assert_file_lacks "$FAKE_LOG" " diff "
}

test_kc_refuses_without_guard() {
  pins
  RC=0
  bash -c "source '$REPO_DIR/scripts/lib-context.sh'; kc get pods" > "$SANDBOX/g.log" 2>&1 || RC=$?
  assert_eq "$RC" 1
  assert_eq "$(count_calls 'get pods')" 0
}

test_deploy_waits_for_every_rollout() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  RC=0
  HOMELAB_K3S_CONTEXT=homelab bash "$REPO_DIR/scripts/deploy-k8s.sh" > "$SANDBOX/s.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "$(tail -5 "$SANDBOX/s.log")"
  want="$(cat "$REPO_DIR"/iac/kubernetes/apps/{default,tools}.yaml | grep -cE '^kind: (Deployment|StatefulSet)')"
  assert_eq "$(count_calls 'rollout status')" "$want"
  assert_file_contains "$FAKE_LOG" "kubectl --context homelab -n tools rollout status deployment/code-server"
}

test_deploy_fails_when_a_rollout_does_not_finish() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  echo "deployment/homebox" > "$SANDBOX/kubeconfig/homelab.rollout-fail"
  RC=0
  HOMELAB_K3S_CONTEXT=homelab bash "$REPO_DIR/scripts/deploy-k8s.sh" > "$SANDBOX/s.log" 2>&1 || RC=$?
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/s.log" "NOT READY: default deployment/homebox"
}
