#!/usr/bin/env bash
# Regression tests for scripts/backup-app-data.sh (run via tests/run.sh).

ORIG=("default Deployment web 2" "default StatefulSet db 1" "tools Deployment notes 1" "tools Deployment idle 0")

test_fixture_uses_documentation_addresses() {
  ! grep -E 'ip: ' "$HOSTS_YAML" | grep -vqE 'ip: 192\.0\.2\.' || fail "fixture must use 192.0.2.0/24 only"
}

test_unknown_argument_is_rejected_without_side_effects() {
  k3s_state "${ORIG[@]}"
  run_backup --dryrun
  assert_eq "$RC" 2 "exit code"
  assert_file_contains "$SANDBOX/out.log" "unknown argument: --dryrun"
  assert_eq "$(wc -l < "$FAKE_LOG")" 0 "external calls"
  [ ! -e "$BACKUP_LOG_FILE" ] || fail "log file written"
}

test_help_exits_zero() {
  run_backup --help
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/out.log" "usage:"
}

test_dry_run_copies_and_scales_nothing() {
  k3s_state "${ORIG[@]}"
  run_backup --dry-run
  assert_eq "$RC" 0 "exit code"
  assert_eq "$(count_calls 'rsync ')" 0 "rsync calls"
  assert_eq "$(count_calls ' scale ')" 0 "scale calls"
}

test_k3s_quiesced_once_and_restored() {
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$RC" 0 "exit code ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas db)" 1
  assert_eq "$(k3s_replicas notes)" 1
  assert_eq "$(k3s_replicas idle)" 0
  # One scale-down per non-zero workload, not one per node.
  assert_eq "$(count_calls 'scale deployment web --replicas=0')" 1 "web scale-downs"
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 3 "k3s PVC copies"
  [ ! -e "$BACKUP_STATE_DIR/k3s-replicas.tsv" ] || fail "state file left behind"
}

test_unreadable_namespace_scales_nothing() {
  # Old bug: default was scaled to 0, then a failed read of tools skipped
  # the restore and left default at 0.
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-get-tools"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_eq "$(count_calls ' scale ')" 0 "scale calls"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
}

test_failed_restore_keeps_originals_for_next_run() {
  # Old bug: a failed restore made the next node record 0 as "original".
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-scale-web"
  run_backup
  assert_eq "$RC" 1 "first run exit code"
  assert_eq "$(k3s_replicas db)" 1 "db restored"
  assert_file_contains "$BACKUP_STATE_DIR/k3s-replicas.tsv" "default Deployment web 2"
  # web could not even be scaled down; force the worst case: it is now 0.
  rm -f "$SANDBOX/fail-scale-web"
  sed -i 's/^default Deployment web .*/default Deployment web 0/' "$SANDBOX/k3s.state"
  run_backup
  assert_eq "$RC" 0 "second run exit code ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(k3s_replicas web)" 2 "web back to its original count"
  [ ! -e "$BACKUP_STATE_DIR/k3s-replicas.tsv" ] || fail "state file left behind"
}

test_pods_that_do_not_stop_block_the_copy_and_are_restored() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/pods-stuck"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas notes)" 1
}

test_killed_run_restores_workloads() {
  k3s_state "${ORIG[@]}"
  echo rancher/k3s/storage > "$SANDBOX/kill-on-rsync"
  run_backup
  assert_eq "$RC" 130 "exit code"
  assert_file_contains "$SANDBOX/out.log" "run ended with k3s workloads scaled down; restoring"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas db)" 1
  [ ! -e "$BACKUP_STATE_DIR/k3s-replicas.tsv" ] || fail "state file left behind"
}

test_no_k3s_node_answers_scales_nothing() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-readyz"
  run_backup
  assert_eq "$RC" 1
  assert_eq "$(count_calls ' scale ')" 0 "scale calls"
}
