#!/usr/bin/env bash
# Phase 1 regression tests for scripts/backup-app-data.sh: locking, strict
# discovery, Docker quiesce state, Postgres dumps, dry run, per-target status.

ORIG=("default Deployment web 2" "tools Deployment notes 1")
STATUS() { echo "$NAS_ROOT/backups/homelab/backup-status.json"; }
PGDIR() { echo "$NAS_ROOT/backups/homelab/current/postgres/dbhost"; }
json() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$(STATUS)" "$1"; }

# ── locking ──
test_second_run_is_refused_while_locked() {
  k3s_state "${ORIG[@]}"
  mkdir -p "$BACKUP_STATE_DIR"
  exec 8>"$BACKUP_STATE_DIR/backup-app-data.lock"
  flock -n 8 || fail "could not take the lock in the test"
  run_backup
  assert_eq "$RC" 75 "exit code"
  assert_file_contains "$SANDBOX/out.log" "holds"
  assert_eq "$(count_calls 'ssh ')" 0 "ssh calls"
}

test_lock_is_released_after_a_run() {
  k3s_state "${ORIG[@]}"
  run_backup
  run_backup
  assert_eq "$RC" 0 "second run ($(tail -3 "$SANDBOX/out.log"))"
}

# ── strict plan ──
use_fixture() {
  cp -r "$HOMELAB_INVENTORY_DIR" "$SANDBOX/inventory"
  export HOMELAB_INVENTORY_DIR="$SANDBOX/inventory"
}

test_inventory_problem_aborts_before_any_work() {
  k3s_state "${ORIG[@]}"
  use_fixture
  sed -i 's/label: app2,/label: app1,/' "$HOMELAB_INVENTORY_DIR/hosts.yml"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "the backup plan could not be read from the inventory"
  assert_file_contains "$SANDBOX/out.log" "duplicate backup label app1"
  assert_eq "$(count_calls 'ssh ')" 0 "ssh calls"
  assert_eq "$(count_calls 'rsync ')" 0 "rsync calls"
}

test_unparseable_inventory_aborts() {
  use_fixture
  echo "guests: [unclosed" >> "$HOMELAB_INVENTORY_DIR/hosts.yml"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "could not be read from the inventory"
  assert_eq "$(count_calls 'ssh ')" 0 "ssh calls"
}

# ── Docker quiesce ──
test_only_running_services_are_stopped_and_started() {
  k3s_state "${ORIG[@]}"
  printf 'web\n' > "$SANDBOX/compose-running"
  run_backup
  assert_eq "$RC" 0 "exit code ($(tail -3 "$SANDBOX/out.log"))"
  assert_file_contains "$FAKE_LOG" "ssh root@192.0.2.20 docker compose -f '/srv/app2/compose.yaml' start web"
  assert_file_lacks "$FAKE_LOG" "start web worker"
  # dbhost has a postgres dump: it is never stopped.
  assert_file_lacks "$FAKE_LOG" "ssh root@192.0.2.30 docker compose -f '/srv/db/compose.yaml' stop"
}

test_failed_stop_skips_copy_and_restarts() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-stop"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_eq "$(count_rsync '/srv/app2/')" 0 "app2 copies"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' start web worker"
  assert_eq "$(count_rsync '/srv/app1/')" 1 "other targets still run"
}

test_unreadable_service_state_skips_copy_without_stopping() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-ps"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_eq "$(count_calls "compose.yaml' stop")" 0 "stops"
  assert_eq "$(count_rsync '/srv/app2/')" 0 "app2 copies"
}

test_killed_during_docker_copy_restarts_services() {
  k3s_state "${ORIG[@]}"
  echo /srv/app2/ > "$SANDBOX/kill-on-rsync"
  run_backup
  assert_eq "$RC" 130 "exit code"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' start web worker"
}

# ── Postgres ──
test_cluster_dump_is_promoted_and_named() {
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$RC" 0 "exit code ($(tail -3 "$SANDBOX/out.log"))"
  assert_file_contains "$FAKE_LOG" "ssh root@192.0.2.30 docker exec db-1 pg_dumpall -U app"
  assert_eq "$(find "$(PGDIR)" -name 'cluster_*.sql' | wc -l)" 1 "cluster dumps"
  assert_eq "$(find "$(PGDIR)" -name '.*partial' | wc -l)" 0 "partials"
}

test_truncated_dump_is_rejected() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/pg-truncated"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "incomplete"
  assert_eq "$(find "$(PGDIR)" -type f | wc -l)" 0 "files left"
}

test_failed_dump_logs_error_and_leaves_nothing() {
  k3s_state "${ORIG[@]}"
  touch "$SANDBOX/fail-pg"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$BACKUP_LOG_FILE" "pg_dump: error: connection failed"
  assert_eq "$(find "$(PGDIR)" -type f | wc -l)" 0 "files left"
}

test_retention_keeps_seven_and_ignores_old_naming() {
  k3s_state "${ORIG[@]}"
  mkdir -p "$(PGDIR)"
  for d in 01 02 03 04 05 06 07 08 09; do
    touch "$(PGDIR)/cluster_200001${d}-040000.sql" "$(PGDIR)/all_200001${d}-040000.sql"
  done
  run_backup
  assert_eq "$RC" 0 "exit code"
  assert_eq "$(find "$(PGDIR)" -name 'cluster_*.sql' | wc -l)" 7 "cluster dumps kept"
  [ ! -e "$(PGDIR)/cluster_20000101-040000.sql" ] || fail "oldest dump kept"
  assert_eq "$(find "$(PGDIR)" -name 'all_*.sql' | wc -l)" 9 "old-naming files untouched"
}

# ── dry run ──
test_dry_run_writes_nothing_to_the_nas() {
  k3s_state "${ORIG[@]}"
  run_backup --dry-run
  assert_eq "$RC" 0
  assert_eq "$(find "$NAS_ROOT" -mindepth 1 | wc -l)" 0 "entries under NAS_ROOT"
  assert_eq "$(count_calls 'ssh ')" 0 "ssh calls"
}

# ── per-target status ──
test_status_records_each_target() {
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$(json 'sorted(d["targets"])')" "['guest:app1', 'guest:app2', 'guest:dbhost', 'k3s:k3s-a', 'k3s:k3s-b', 'k3s:k3s-c', 'postgres:dbhost']"
  assert_eq "$(json 'd["targets"]["postgres:dbhost"]["result"]')" ok
  assert_eq "$(json 'd["targets"]["postgres:dbhost"]["artifact"].split("/")[-1].startswith("cluster_")')" True
  assert_eq "$(json 'd["targets"]["guest:app1"]["source"]')" "root@192.0.2.10:/srv/app1"
}

test_failed_target_keeps_its_previous_last_success() {
  k3s_state "${ORIG[@]}"
  run_backup
  first="$(json 'd["targets"]["postgres:dbhost"]["last_success"]')"
  touch "$SANDBOX/fail-pg"
  run_backup
  assert_eq "$(json 'd["targets"]["postgres:dbhost"]["result"]')" failed
  assert_eq "$(json 'd["targets"]["postgres:dbhost"]["last_success"]')" "$first" "carried forward"
  assert_eq "$(json 'd["targets"]["guest:app1"]["result"]')" ok
  assert_eq "$(json 'd["success"]')" 0
}

# ── pause instead of stop (backup.pause; OpenBao reseals on restart) ──
pause_app2() {
  use_fixture
  sed -i 's|type: docker, sources: \[/srv/app2\]}|type: docker, sources: [/srv/app2], pause: [/srv/app2]}|' "$HOMELAB_INVENTORY_DIR/hosts.yml"
  grep -q 'pause: \[/srv/app2\]' "$HOMELAB_INVENTORY_DIR/hosts.yml" || fail "fixture edit did not apply"
}

test_paused_source_is_frozen_not_stopped() {
  k3s_state "${ORIG[@]}"
  pause_app2
  run_backup
  assert_eq "$RC" 0 "exit code ($(tail -3 "$SANDBOX/out.log"))"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' pause"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' unpause web worker"
  assert_eq "$(count_calls "/srv/app2/compose.yaml' stop")" 0 "stops"
  assert_eq "$(count_calls "/srv/app2/compose.yaml' start")" 0 "starts"
  assert_eq "$(count_rsync '/srv/app2/')" 1 "app2 copies"
  assert_file_contains "$SANDBOX/out.log" "pausing /srv/app2 (web worker) for consistent snapshot"
  assert_file_contains "$SANDBOX/out.log" "unpausing /srv/app2/compose.yaml (web worker)"
  # pause happens before the copy, unpause after it
  local p c u
  p=$(grep -n "app2/compose.yaml' pause" "$FAKE_LOG" | cut -d: -f1)
  c=$(grep -n "^rsync .*/srv/app2/" "$FAKE_LOG" | head -1 | cut -d: -f1)
  u=$(grep -n "app2/compose.yaml' unpause" "$FAKE_LOG" | cut -d: -f1)
  [ "$p" -lt "$c" ] && [ "$c" -lt "$u" ] || fail "order pause=$p copy=$c unpause=$u"
}

test_failed_pause_skips_copy_and_unpauses() {
  k3s_state "${ORIG[@]}"
  pause_app2
  touch "$SANDBOX/fail-pause"
  run_backup
  assert_eq "$RC" 1 "exit code"
  assert_eq "$(count_rsync '/srv/app2/')" 0 "app2 copies"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' unpause web worker"
  assert_eq "$(count_calls "/srv/app2/compose.yaml' start")" 0 "starts"
}

test_unpause_failure_is_reported() {
  k3s_state "${ORIG[@]}"
  pause_app2
  touch "$SANDBOX/fail-unpause"
  run_backup
  assert_file_contains "$SANDBOX/out.log" "UNPAUSE FAILED for /srv/app2/compose.yaml"
}

test_every_planned_target_is_parsed_including_jumped_ones() {
  # The parsed lists must equal the planner's target list; a guest behind a
  # jump host (the Caddy LXC on the media VLAN) is one of them.
  k3s_state "${ORIG[@]}"
  use_fixture
  sed -i 's|backup: {label: app1, type: native, sources: \[/srv/app1\]}|backup: {label: app1, type: native, jump: root@192.0.2.40, sources: [/srv/app1]}|' "$HOMELAB_INVENTORY_DIR/hosts.yml"
  grep -q 'jump: root@192.0.2.40' "$HOMELAB_INVENTORY_DIR/hosts.yml" || fail "fixture edit did not apply"
  run_backup
  assert_eq "$RC" 0 "$(tail -5 "$SANDBOX/out.log")"
  assert_file_lacks "$SANDBOX/out.log" "parsed targets differ"
  assert_file_contains "$FAKE_LOG" "-J root@192.0.2.40"
}

test_recovery_never_runs_as_a_dry_run() {
  run_backup --dry-run --k3s-recover
  assert_eq "$RC" 2
  assert_eq "$(count_calls 'ssh ')" 0
}
