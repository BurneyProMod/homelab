#!/usr/bin/env bash
# scripts/restore-app-data.sh against recovery points made by the fake backup.

ORIG=("default Deployment web 1")
SNAPS() { echo "$NAS_ROOT/backups/homelab/snapshots"; }
point() { find "$(SNAPS)" -mindepth 1 -maxdepth 1 -name '2*' -printf '%f\n' | sort | tail -1; }
restore() { RC=0; bash "$REPO_DIR/scripts/restore-app-data.sh" "$@" > "$SANDBOX/rout.log" 2>&1 || RC=$?; }
backup_once() { k3s_state "${ORIG[@]}"; run_backup; assert_eq "$RC" 0 "backup ($(tail -3 "$SANDBOX/out.log"))"; : > "$FAKE_LOG"; }

test_verify_passes_on_a_fresh_point() {
  backup_once
  restore verify
  assert_eq "$RC" 0 "verify ($(cat "$SANDBOX/rout.log"))"
  assert_file_contains "$SANDBOX/rout.log" "0 problem(s)"
}

test_verify_catches_a_lost_file() {
  backup_once
  rm "$(SNAPS)/$(point)/native/app1/srv_app1/data.txt"
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "guest:app1: native/app1/srv_app1: 1 path(s) in .owners are absent"
}

test_verify_catches_a_truncated_dump() {
  backup_once
  f="$(find "$(SNAPS)/$(point)/postgres/dbhost" -name 'cluster_*.sql')"
  head -n 1 "$f" > "$f.t" && mv "$f.t" "$f"
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "has no completion marker"
}

test_verify_reports_missing_targets() {
  k3s_state "${ORIG[@]}"
  echo /srv/app1/ > "$SANDBOX/rsync-fail"
  run_backup
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "guest:app1: no good copy"
}

test_list_shows_points() {
  backup_once
  restore list
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/rout.log" "7 targets: 7 fresh"
}

test_restore_without_apply_only_plans() {
  backup_once
  restore restore latest guest:app1 /srv/app1
  assert_eq "$RC" 0 "($(cat "$SANDBOX/rout.log"))"
  assert_file_contains "$SANDBOX/rout.log" "-> root@192.0.2.10:/srv/app1.restored-"
  assert_eq "$(wc -l < "$FAKE_LOG")" 0 "remote calls"
}

test_restore_apply_copies_beside_live_path_and_applies_owners() {
  backup_once
  restore restore latest guest:app1 /srv/app1 --apply
  assert_eq "$RC" 0 "($(cat "$SANDBOX/rout.log"))"
  assert_file_contains "$FAKE_LOG" "root@192.0.2.10:/srv/app1.restored-"
  assert_file_contains "$FAKE_LOG" "chown -h"
  assert_file_lacks "$FAKE_LOG" "root@192.0.2.10:/srv/app1/"
}

test_restore_refuses_the_live_path() {
  backup_once
  restore restore latest guest:app1 /srv/app1 --to /srv/app1/ --apply
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/rout.log" "refusing to restore over the live path"
  assert_eq "$(wc -l < "$FAKE_LOG")" 0 "remote calls"
}

test_restore_refuses_an_existing_destination() {
  backup_once
  touch "$SANDBOX/remote-exists"
  restore restore latest guest:app1 /srv/app1 --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "already exists"
  assert_eq "$(count_calls 'rsync ')" 0 "copies"
}

test_restore_postgres_copies_the_newest_dump() {
  backup_once
  restore restore latest postgres:dbhost --apply
  assert_eq "$RC" 0 "($(cat "$SANDBOX/rout.log"))"
  assert_file_contains "$FAKE_LOG" "cluster_"
  assert_file_contains "$FAKE_LOG" "root@192.0.2.30:/root/restore-dbhost-"
}

test_restore_waits_for_a_running_backup() {
  backup_once
  exec 8>"$BACKUP_STATE_DIR/backup-app-data.lock"; flock -n 8
  restore restore latest guest:app1 /srv/app1 --apply
  assert_eq "$RC" 75
  assert_file_contains "$SANDBOX/rout.log" "a backup run is in progress"
}

test_unknown_target_is_a_usage_error() {
  backup_once
  restore restore latest guest:nope /srv/x
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/rout.log" "guest:nope is not in recovery point"
}
