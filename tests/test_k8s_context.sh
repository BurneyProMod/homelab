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
    # deploy: 1 (refused); drift check: 2 (could not check, not "drift")
    assert_eq "$RC" "$([ "$s" = check-k8s-drift.sh ] && echo 2 || echo 1)" "$s"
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
  want="$(cat "$REPO_DIR"/iac/kubernetes/apps/{default,tools,logging}.yaml | grep -cE '^kind: (Deployment|StatefulSet|DaemonSet)')"
  assert_eq "$(count_calls 'rollout status')" "$want"
  assert_file_contains "$FAKE_LOG" "kubectl --context homelab -n tools rollout status deployment/code-server"
  assert_file_contains "$FAKE_LOG" "kubectl --context homelab -n logging rollout status daemonset/fluent-bit"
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

deploy_k8s() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  RC=0
  HOMELAB_K3S_CONTEXT=homelab bash "$REPO_DIR/scripts/deploy-k8s.sh" > "$SANDBOX/s.log" 2>&1 || RC=$?
}
lease_holder() { python3 -c 'import json,os; st=json.load(open(os.environ["SANDBOX"]+"/k3s.json")); print(" ".join(l["spec"]["holderIdentity"] for l in st["leases"].values()))'; }

test_deploy_takes_and_releases_the_cluster_lease() {
  deploy_k8s
  assert_eq "$RC" 0 "$(tail -5 "$SANDBOX/s.log")"
  assert_file_contains "$SANDBOX/s.log" "lease kube-system/homelab-maintenance taken by deploy-k8s@"
  assert_eq "$(lease_holder)" "" "lease released"
}

test_deploy_refuses_while_a_backup_holds_the_lease() {
  k3s_state "default Deployment web 0"
  python3 "$REPO_DIR/scripts/k3s_maintenance.py" --kubectl "python3 $REPO_DIR/tests/fixtures/fake-kube.py" \
    lease-acquire backup-app-data@runner > /dev/null
  deploy_k8s
  assert_eq "$RC" 75
  assert_file_contains "$SANDBOX/s.log" "cluster maintenance lock held by 'backup-app-data@runner'"
  assert_eq "$(count_calls ' apply ')" 0 "nothing applied"
  assert_eq "$(lease_holder)" "backup-app-data@runner" "the backup's lease is left alone"
}

test_deploy_refuses_while_backup_marks_are_pending() {
  k3s_state "default Deployment web 0"
  python3 - <<'PY'
import json, os, subprocess
subprocess.run(["python3", os.environ["REPO_DIR"] + "/tests/fixtures/fake-kube.py", "get", "lease", "x"], capture_output=True)
f = os.environ["SANDBOX"] + "/k3s.json"
st = json.load(open(f))
st["objects"][0]["metadata"]["annotations"]["homelab.burney.network/backup-replicas"] = "2"
json.dump(st, open(f, "w"))
PY
  deploy_k8s
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/s.log" "default/Deployment/web: homelab.burney.network/backup-replicas=2"
  assert_file_contains "$SANDBOX/s.log" "backup-app-data.sh --k3s-recover"
  assert_eq "$(count_calls ' apply ')" 0 "nothing applied"
  assert_eq "$(lease_holder)" "" "lease released on the way out"
}

# ── scripts/check-k8s-drift.sh exit codes: 0 clean, 1 drift, 2 error ────────
k8s_drift() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab "$PIN_UID"; touch "$SANDBOX/kubeconfig/homelab.ok"
  RC=0; bash "$REPO_DIR/scripts/check-k8s-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
}

test_k8s_drift_clean_is_0() {
  k8s_drift
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
}

test_k8s_drift_diff_is_1() {
  mkdir -p "$SANDBOX/kubeconfig"; echo 1 > "$SANDBOX/kubeconfig/homelab.diff-rc"
  k8s_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: iac/kubernetes/apps/default.yaml"
}

test_k8s_drift_kubectl_failure_is_2_not_drift() {
  mkdir -p "$SANDBOX/kubeconfig"; echo 2 > "$SANDBOX/kubeconfig/homelab.diff-rc"
  k8s_drift
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "ERROR: kubectl diff"
  assert_file_lacks "$SANDBOX/d.log" "DRIFT:"
}

test_k8s_drift_secret_notfound_is_drift_other_errors_are_2() {
  mkdir -p "$SANDBOX/kubeconfig"
  echo 'Error from server (NotFound): secrets "x" not found' > "$SANDBOX/kubeconfig/homelab.secret-err"
  k8s_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: secret default/homarr-secret missing"
  echo 'Unable to connect to the server: dial tcp: i/o timeout' > "$SANDBOX/kubeconfig/homelab.secret-err"
  k8s_drift
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "ERROR: cannot read secret default/homarr-secret"
}

test_k8s_drift_wrong_cluster_is_2() {
  kubeconfig homelab https://192.0.2.70:6443 "$(CA trusted)"
  live_uid homelab 99999999-0000-0000-0000-000000000000
  RC=0; bash "$REPO_DIR/scripts/check-k8s-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "is not the pinned homelab cluster"
}

test_missing_key_is_not_also_reported_ok() {
  mkdir -p "$SANDBOX/kubeconfig"
  echo SUDO_PASSWORD > "$SANDBOX/kubeconfig/homelab.keys"
  k8s_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: secret tools/code-server-secret missing key PASSWORD"
  assert_file_lacks "$SANDBOX/d.log" "OK: secret tools/code-server-secret"
  assert_eq "$(count_calls 'get secret ')" 4
}
