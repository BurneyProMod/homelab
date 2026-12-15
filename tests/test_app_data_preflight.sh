#!/usr/bin/env bash
# scripts/check-app-data-freshness.py (update preflight for app data).

ORIG=("default Deployment web 1")
SNAPS() { echo "$NAS_ROOT/backups/homelab/snapshots"; }
point() { find "$(SNAPS)" -mindepth 1 -maxdepth 1 -name '2*' -printf '%f\n' | sort | tail -1; }
preflight() {
  RC=0
  HOMELAB_INVENTORY_DIR="$REPO_DIR/tests/fixtures/inventory" \
    python3 "$REPO_DIR/scripts/check-app-data-freshness.py" "$@" > "$SANDBOX/pout.log" 2>&1 || RC=$?
}
backup_once() { k3s_state "${ORIG[@]}"; run_backup; }

test_fresh_targets_pass_with_verify() {
  backup_once
  preflight --vmid 900 --vmid 902 --vmid 920 --verify
  assert_eq "$RC" 0 "($(cat "$SANDBOX/pout.log"))"
  assert_file_contains "$SANDBOX/pout.log" "OK          902 dbhost         postgres:dbhost"
  assert_file_contains "$SANDBOX/pout.log" "0 problem(s)"
}

test_failed_target_blocks() {
  k3s_state "${ORIG[@]}"
  echo /srv/app1/ > "$SANDBOX/rsync-fail"
  run_backup
  preflight --vmid 900
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pout.log" "FAILED      900 app1           guest:app1"
}

test_carried_copy_blocks() {
  backup_once
  python3 - "$(SNAPS)/$(point)/SNAPSHOT.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["targets"]["guest:app2"]["copy"] = "carried"; json.dump(d, open(sys.argv[1], "w"))
PY
  preflight --vmid 901
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pout.log" "NOT-IN-POINT"
}

test_old_point_blocks() {
  backup_once
  mv "$(SNAPS)/$(point)" "$(SNAPS)/2000-01-01T000000"
  preflight --vmid 115
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pout.log" "STALE     recovery point 2000-01-01T000000"
}

test_guest_without_app_data_passes() {
  backup_once
  preflight --vmid 115
  assert_eq "$RC" 0 "($(cat "$SANDBOX/pout.log"))"
  assert_file_contains "$SANDBOX/pout.log" "no app-data targets"
}

test_corrupt_point_fails_verify() {
  backup_once
  rm "$(SNAPS)/$(point)/docker/app2/srv_app2/data.txt"
  preflight --vmid 901 --verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pout.log" "PROBLEM guest:app2: docker/app2/srv_app2: 1 of 2 path(s) in .owners are absent"
}

test_no_backup_state_is_an_error() {
  preflight --vmid 900
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/pout.log" "cannot read backup state"
}

test_unknown_vmid_is_an_error() {
  backup_once
  preflight --vmid 4242
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/pout.log" "VMIDs not in the inventory: [4242]"
}

test_stopped_guest_still_needs_its_target() {
  backup_once
  cp -r "$REPO_DIR/tests/fixtures/inventory" "$SANDBOX/inv"
  sed -i '/id: 900,/s/state: running/state: stopped/' "$SANDBOX/inv/hosts.yml"
  python3 - "$NAS_ROOT/backups/homelab/backup-status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); del d["targets"]["guest:app1"]; json.dump(d, open(sys.argv[1], "w"))
PY
  RC=0; HOMELAB_INVENTORY_DIR="$SANDBOX/inv" python3 "$REPO_DIR/scripts/check-app-data-freshness.py" --vmid 900 \
    > "$SANDBOX/pout.log" 2>&1 || RC=$?
  assert_eq "$RC" 1 "$(cat "$SANDBOX/pout.log")"
  assert_file_contains "$SANDBOX/pout.log" "MISSING     900 app1           guest:app1"
}

test_all_includes_database_and_k3s_targets_and_reports_run_failure() {
  backup_once
  preflight --all
  assert_eq "$RC" 0 "$(cat "$SANDBOX/pout.log")"
  assert_file_contains "$SANDBOX/pout.log" "postgres:dbhost"
  assert_file_contains "$SANDBOX/pout.log" "k3s:k3s-b"
  touch "$SANDBOX/fail-pg"
  run_backup
  preflight --all
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pout.log" "latest run failed"
  assert_file_contains "$SANDBOX/pout.log" "dump failed for dbhost"
}
