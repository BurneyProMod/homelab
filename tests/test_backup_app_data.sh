#!/usr/bin/env bash
# Regression tests for scripts/backup-app-data.sh (run via tests/run.sh).

ORIG=("default Deployment web 2" "default StatefulSet db 1" "tools Deployment notes 1" "tools Deployment idle 0")

test_fixture_uses_documentation_addresses() {
  ! grep -hoE 'ip: [^,}]+' "$HOMELAB_INVENTORY_DIR"/*.yml | grep -vqE 'ip: 192\.0\.2\.' || fail "fixture must use 192.0.2.0/24 only"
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

lease_free() { python3 -c 'import json,os; st=json.load(open(os.environ["SANDBOX"]+"/k3s.json")); assert not st["leases"], st["leases"]' || fail "cluster lease not released"; }

test_dry_run_copies_and_scales_nothing() {
  k3s_state "${ORIG[@]}"
  run_backup --dry-run
  assert_eq "$RC" 0 "exit code"
  assert_eq "$(count_calls 'rsync ')" 0 "rsync calls"
  assert_eq "$(count_calls ' patch ')" 0 "patch calls"
  assert_eq "$(count_calls 'lease')" 0 "lease calls"
}

test_k3s_quiesced_once_and_restored() {
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$RC" 0 "exit code ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas db)" 1
  assert_eq "$(k3s_replicas notes)" 1
  assert_eq "$(k3s_replicas idle)" 0
  # One scale-down and one restore per non-zero workload, not one per node;
  # a workload already at 0 is never touched.
  assert_eq "$(count_calls 'patch deployment web')" 2 "web patches"
  assert_eq "$(count_calls 'patch deployment idle')" 0 "idle patches"
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 3 "k3s PVC copies"
  assert_eq "$(k3s_marks)" "" "objects left marked"
  assert_file_contains "$SANDBOX/out.log" "lease kube-system/homelab-maintenance taken by backup-app-data@"
  lease_free
}

test_unreadable_namespace_scales_nothing() {
  # Old bug: default was scaled to 0, then a failed read of tools skipped
  # the restore and left default at 0.
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-get-tools"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "cannot read workloads, nothing changed"
  assert_eq "$(count_calls ' patch ')" 0 "patch calls"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
  lease_free
}

test_failed_restore_is_finished_by_the_next_run_or_recover() {
  k3s_state "${ORIG[@]}"
  echo 1 > "$SANDBOX/fail-patch-web"   # the scale-down works, the restore fails
  run_backup
  assert_eq "$RC" 1 "first run exit code"
  assert_file_contains "$SANDBOX/out.log" "NEEDS ATTENTION default/Deployment/web: could not scale back to 2"
  assert_eq "$(k3s_replicas web)" 0 "web still down"
  assert_eq "$(k3s_replicas db)" 1 "db restored"
  assert_eq "$(k3s_marks)" "web" "the original count stays on the object"
  lease_free
  # --k3s-recover finishes it, without the NAS.
  rm -f "$SANDBOX/fail-patch-web"
  touch "$SANDBOX/nas-unmounted"
  RC=0; bash "$REPO_DIR/scripts/backup-app-data.sh" --k3s-recover > "$SANDBOX/out.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "recover ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(k3s_replicas web)" 2 "web back to its original count"
  assert_eq "$(k3s_marks)" ""
  lease_free
}

test_next_run_restores_marks_left_behind_first() {
  # A run killed with SIGKILL (no trap) left web marked and at 0.
  k3s_state "${ORIG[@]}"
  echo 1 > "$SANDBOX/fail-patch-web"; run_backup; rm -f "$SANDBOX/fail-patch-web"
  run_backup
  assert_eq "$RC" 0 "second run ($(cat "$SANDBOX/out.log"))"
  assert_file_contains "$SANDBOX/out.log" "1 object(s) still marked by an earlier run; restoring them first"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 6 "both runs copied (second after restore)"
}

test_concurrent_change_during_quiesce_undoes_and_skips_the_copy() {
  # Someone scales db between our read and our patch: the patch fails
  # (resourceVersion test), nothing of db is touched, web is put back.
  k3s_state "${ORIG[@]}"
  echo 3 > "$SANDBOX/concurrent-db"
  run_backup
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "default/StatefulSet/db: not changed"
  assert_eq "$(k3s_replicas db)" 3 "the other change is kept"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_marks)" ""
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
  lease_free
}

test_pods_that_do_not_stop_block_the_copy_and_are_restored() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/pods-stuck"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "still running after 2s: default/stuck-0"
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas notes)" 1
  lease_free
}

test_killed_run_restores_workloads() {
  k3s_state "${ORIG[@]}"
  echo rancher/k3s/storage > "$SANDBOX/kill-on-rsync"
  run_backup
  assert_eq "$RC" 130 "exit code"
  assert_file_contains "$SANDBOX/out.log" "run ended with k3s workloads scaled down; restoring"
  assert_eq "$(k3s_replicas web)" 2
  assert_eq "$(k3s_replicas db)" 1
  assert_eq "$(k3s_marks)" ""
  lease_free
}

test_lease_held_by_a_deploy_skips_k3s_without_scaling() {
  k3s_state "${ORIG[@]}"
  python3 "$REPO_DIR/scripts/k3s_maintenance.py" --kubectl "python3 $REPO_DIR/tests/fixtures/fake-kube.py" \
    lease-acquire deploy-k8s@burndev > /dev/null
  K3S_LEASE_WAIT=0 run_backup
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "cluster maintenance lock held by 'deploy-k8s@burndev'"
  assert_eq "$(count_calls ' patch ')" 0 "patch calls"
  assert_eq "$(count_rsync 'rancher/k3s/storage')" 0 "k3s PVC copies"
  assert_eq "$(count_rsync '/srv/app1')" 1 "other targets still backed up"
}

test_no_k3s_node_answers_scales_nothing() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-readyz"
  run_backup
  assert_eq "$RC" 1
  assert_eq "$(count_calls ' patch ')" 0 "patch calls"
}

test_docker_volumes_are_copied_one_by_one() {
  k3s_state "${ORIG[@]}"
  printf 'app2_data\n%s\n' "$(printf 'a%.0s' {1..64})" > "$SANDBOX/volumes"
  run_backup
  assert_eq "$RC" 0 "$(tail -3 "$SANDBOX/out.log")"
  assert_eq "$(count_rsync '/var/lib/docker/volumes/app2_data/_data')" 2 "named volume (guests app2 and dbhost)"
  assert_eq "$(count_calls "volumes/$(printf 'a%.0s' {1..64})")" 0 "anonymous volume skipped"
}

test_failed_volume_listing_fails_the_target_instead_of_looking_empty() {
  # Old bug: `docker volume ls 2>/dev/null || true` made a failure look like
  # "no volumes": the guest was reported fresh with day-old volume copies.
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-volumes"
  run_backup
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/out.log" "WARN: cannot list docker volumes on app2; volume data not copied"
  assert_file_contains "$SANDBOX/backup.log" "Cannot connect to the Docker daemon"
  assert_file_contains "$SANDBOX/out.log" "FINISHED WITH"
  assert_file_contains "$SANDBOX/out.log" "guest:app2"
}

test_sqlite_snapshot_copy_uses_the_jump_host() {
  # Old bug: the snapshot rsync ignored bjump and went straight to the host.
  k3s_state "${ORIG[@]}"
  cp -r "$HOMELAB_INVENTORY_DIR" "$SANDBOX/inventory"
  python3 - "$SANDBOX/inventory/hosts.yml" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
d["physical_hosts"] = [{"id": "kiosk", "ip": "192.0.2.90", "ssh_user": "op",
                        "backup": {"label": "kiosk", "type": "native", "jump": "op@192.0.2.91",
                                   "sources": ["sqlite:/var/lib/app/app.db"]}}]
yaml.safe_dump(d, open(sys.argv[1], "w"), default_flow_style=None, sort_keys=False)
PY
  HOMELAB_INVENTORY_DIR="$SANDBOX/inventory" run_backup
  assert_eq "$RC" 0 "$(tail -3 "$SANDBOX/out.log")"
  assert_file_contains "$FAKE_LOG" "-J op@192.0.2.91 op@192.0.2.90:.cache/homelab-backup/app.db"
  # The snapshot is checked on the host before it is copied; a bad one fails the target.
  assert_file_contains "$FAKE_LOG" 'PRAGMA integrity_check'
  touch "$SANDBOX/sqlite-corrupt"
  HOMELAB_INVENTORY_DIR="$SANDBOX/inventory" run_backup
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/backup.log" "sqlite snapshot failed (or failed PRAGMA integrity_check) for /var/lib/app/app.db"
  assert_file_contains "$SANDBOX/out.log" "standalone:kiosk"
}
