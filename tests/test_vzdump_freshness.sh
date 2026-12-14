#!/usr/bin/env bash
# scripts/check-backup-freshness.py against a fake cluster (tests/fixtures/pve.py).

pve() { python3 "$REPO_DIR/tests/fixtures/pve.py" "$SANDBOX/pvesh" "${1:-}"; }
check() {
  RC=0
  python3 "$REPO_DIR/scripts/check-backup-freshness.py" --ssh pve-test \
    --inventory "$REPO_DIR/tests/fixtures/inventory-hosts.yml" "$@" > "$SANDBOX/out.log" 2>&1 || RC=$?
}

test_all_guests_covered_and_fresh() {
  pve; check
  assert_eq "$RC" 0 "exit ($(cat "$SANDBOX/out.log"))"
  assert_file_contains "$SANDBOX/out.log" "3/3 guests covered"
}

test_guest_moved_off_its_jobs_node_is_uncovered() {
  pve 'd["/cluster/resources"][1]["node"] = "pve-a"'
  check
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "UNCOVERED   202"
  assert_file_contains "$SANDBOX/out.log" "job daily-pve-b runs on pve-b, guest is on pve-a"
}

test_inventory_guest_in_no_job_is_uncovered() {
  pve 'd["/cluster/backup"][2]["vmid"] = ""'
  check
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "UNCOVERED   203"
}

test_archive_on_another_nodes_local_storage_is_found() {
  # Old code listed storages from the first node only, so pve-c's `local`
  # was never searched.
  pve 'd["/nodes/pve-c/storage/syn-pve-c/content"].clear(); d["/nodes/pve-c/storage/local/content"].append(arch(203, 1, "qemu"))'
  check
  assert_eq "$RC" 0 "exit ($(cat "$SANDBOX/out.log"))"
}

test_extra_vmid_does_not_hide_a_missing_guest() {
  # Same count (3 archives) but the wrong identities.
  pve 'd["/nodes/pve-b/storage/syn-pve-b/content"][:] = [arch(999, 1)]; d["/cluster/backup"][1]["vmid"] = "202,999"'
  check
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "MISSING     202"
  assert_file_contains "$SANDBOX/out.log" "not in the inventory: 999"
}

test_stale_archive_fails() {
  pve 'd["/nodes/pve-a/storage/syn-pve-a/content"][:] = [arch(201, 40)]'
  check
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "STALE       201"
}

test_no_enabled_job_is_an_error() {
  pve 'for j in d["/cluster/backup"]: j["enabled"] = 0'
  check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "no enabled backup job"
}

test_empty_selection_is_an_error() {
  pve 'for j in d["/cluster/backup"]: j["vmid"] = ""'
  check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "select no guests"
}

test_pool_selection_is_refused() {
  pve 'd["/cluster/backup"][0]["pool"] = "prod"'
  check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "selects by pool"
}

test_offline_node_is_reported_and_skipped() {
  pve 'd["/nodes"][2]["status"] = "offline"; d["/nodes/pve-a/storage/syn-pve-c/content"] = d["/nodes/pve-c/storage/syn-pve-c/content"]; del d["/nodes/pve-c/storage"]'
  check
  assert_eq "$RC" 0 "exit ($(cat "$SANDBOX/out.log"))"
  assert_file_contains "$SANDBOX/out.log" "offline nodes not searched: pve-c"
}

test_vmid_filter_checks_only_those() {
  pve 'd["/nodes/pve-a/storage/syn-pve-a/content"].clear()'
  check --vmid 202
  assert_eq "$RC" 0
}

test_unreachable_cluster_exits_2() {
  check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "cannot query cluster"
}
