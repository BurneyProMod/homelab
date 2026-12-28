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
  assert_file_contains "$SANDBOX/rout.log" "guest:app1: native/app1/srv_app1: 1 of 2 path(s) in .owners are absent"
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
  assert_file_contains "$SANDBOX/rout.log" "refusing to restore over or inside the live path"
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

# A real SQLite snapshot inside a point, as the backup lays it out:
# <target dir>/sqlite_<slug of the db path>/<file>.
add_sqlite() { # point-relative target dir; "corrupt" to break it
  local d; d="$(SNAPS)/$(point)/$1/sqlite_var_lib_app_app.db"
  mkdir -p "$d"
  rm -f "$d/app.db"
  python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("create table t(x)"); c.executemany("insert into t values (?)", [(i,) for i in range(500)]); c.commit()' "$d/app.db"
  if [ "${2:-}" = corrupt ]; then
    python3 -c 'import sys; f=open(sys.argv[1], "r+b"); f.seek(4096); f.write(b"\xff" * 4096)' "$d/app.db"
  fi
}
drill() { RC=0; RESTORE_DRILL_ROOT="$SANDBOX/drill" bash "$REPO_DIR/scripts/restore-app-data.sh" drill "$@" > "$SANDBOX/rout.log" 2>&1 || RC=$?; }
drill_status() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$NAS_ROOT/backups/homelab/restore-drill.json" "$1"; }

test_verify_checks_sqlite_snapshots() {
  backup_once
  add_sqlite native/app1
  restore verify
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  add_sqlite native/app1 corrupt
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "guest:app1: native/app1/sqlite_var_lib_app_app.db/app.db: integrity_check:"
}

test_restore_refuses_a_destination_inside_the_live_path() {
  backup_once
  restore restore latest guest:app1 /srv/app1 --to /srv/app1/old --apply
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/rout.log" "refusing to restore over or inside the live path /srv/app1"
  assert_eq "$(wc -l < "$FAKE_LOG")" 0 "remote calls"
}

test_restore_fails_when_ownership_does_not_check_out() {
  backup_once
  touch "$SANDBOX/owner-mismatch"
  restore restore latest guest:app1 /srv/app1 --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "ownership could not be applied or checked"
  assert_file_contains "$SANDBOX/rout.log" "1 path(s) with the wrong owner"
}

test_restore_docker_volume_beside_its_data() {
  echo "appdata" > "$SANDBOX/volumes"
  backup_once
  restore restore latest guest:app2 volume:appdata --apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$FAKE_LOG" "root@192.0.2.20:/var/lib/docker/volumes/appdata/_data.restored-"
}

test_restore_sqlite_snapshot_and_check_it_on_the_host() {
  backup_once
  add_sqlite native/app1
  restore restore latest guest:app1 sqlite:/var/lib/app/app.db --apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$FAKE_LOG" "root@192.0.2.10:/var/lib/app/app.db.restored-"
  assert_file_contains "$SANDBOX/rout.log" "integrity_check ok"
  touch "$SANDBOX/sqlite-corrupt"
  restore restore latest guest:app1 sqlite:/var/lib/app/app.db --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "fails PRAGMA integrity_check"
}

test_drill_restores_one_target_in_isolation() {
  backup_once
  drill --target guest:app1
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "path(s) restored with their owners"
  assert_file_contains "$SANDBOX/rout.log" "DRILL OK guest:app1"
  assert_file_contains "$SANDBOX/rout.log" "it does not verify the other targets or points"
  assert_eq "$(grep -c '^ssh ' "$FAKE_LOG")" 0 "a drill must not reach any host"
  assert_file_lacks "$FAKE_LOG" "@"
  assert_eq "$(drill_status 'd["success"], d["target"], d["sampled_targets"]')" "(True, 'guest:app1', 1)"
  [ -z "$(ls -A "$SANDBOX/drill")" ] || fail "scratch copy left: $(ls -A "$SANDBOX/drill")"
}

test_drill_failure_keeps_the_last_success_time() {
  backup_once
  drill --target guest:app1
  local ok_at; ok_at="$(drill_status 'd["last_success"]')"
  rm "$(SNAPS)/$(point)/native/app1/srv_app1/data.txt"
  drill --target guest:app1
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "1 of 2 path(s) in .owners are absent"
  assert_eq "$(drill_status 'd["success"], d["last_success"]')" "(False, $ok_at)"
}

test_drill_checks_sqlite_and_postgres_without_loading() {
  backup_once
  add_sqlite native/app1 corrupt
  drill --target guest:app1
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "app.db: integrity_check:"
  drill --target postgres:dbhost
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "complete pg_dump file"
  assert_file_contains "$SANDBOX/rout.log" "(not loaded)"
}

test_drill_rotates_through_targets_and_says_it_sampled() {
  backup_once
  drill
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "(1 of 7 targets with a copy)"
  assert_eq "$(drill_status 'd["eligible_targets"], d["sampled_targets"]')" "(7, 1)"
  assert_file_contains "$NAS_ROOT/backups/homelab/restore-drill.json" "other targets and points are not verified"
}

test_drill_waits_for_a_running_backup() {
  backup_once
  exec 8>"$BACKUP_STATE_DIR/backup-app-data.lock"; flock -n 8
  drill
  assert_eq "$RC" 75
}

test_drill_reports_files_that_cannot_get_their_owner() {
  backup_once
  local o; o="$(SNAPS)/$(point)/native/app1/srv_app1/.owners"
  sed -i 's/^[0-9]*|[0-9]*|f|data.txt$/65534|65534|f|data.txt/' "$o"
  grep -q '^65534|65534|f|data.txt$' "$o" || fail "fixture edit did not apply"
  drill --target guest:app1
  if [ "$(id -u)" = 0 ]; then
    # As root (the runner, the test container) the owner is applied and checked.
    assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  else
    assert_eq "$RC" 1
    assert_file_contains "$SANDBOX/rout.log" "1 path(s) without their owner (not run as root"
  fi
}

test_drill_applies_the_same_checks_as_verify() {
  backup_once
  rm "$(SNAPS)/$(point)/native/app1/srv_app1/.owners"
  drill --target guest:app1
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "native/app1/srv_app1 has no .owners manifest"
}

test_postgres_drill_copies_only_the_newest_dump() {
  backup_once
  local d; d="$(SNAPS)/$(point)/postgres/dbhost"
  cp "$(find "$d" -name 'cluster_*.sql')" "$d/cluster_20000101-000000.sql"
  drill --target postgres:dbhost
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$FAKE_LOG" "--include=/cluster_"
  assert_file_lacks "$FAKE_LOG" "--include=/cluster_2000"
}

app1_copy() { echo "$(SNAPS)/$(point)/native/app1"; }

test_verify_catches_a_lost_source_directory() {
  backup_once
  rm -rf "$(app1_copy)/srv_app1"
  restore verify
  assert_eq "$RC" 1 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "native/app1/srv_app1 is recorded in SNAPSHOT.json and absent"
  drill --target guest:app1
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "is recorded in SNAPSHOT.json and absent"
}

test_a_carried_copy_keeps_its_recorded_contents() {
  backup_once
  echo /srv/app1/ > "$SANDBOX/rsync-fail"
  run_backup
  rm "$SANDBOX/rsync-fail"
  assert_eq "$(python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))["targets"]["guest:app1"]; print(t["copy"], t["parts"])' \
    "$(SNAPS)/$(point)/SNAPSHOT.json")" "carried ['srv_app1']"
}

test_verify_says_when_a_point_records_no_contents() {
  backup_once
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p))
for t in d["targets"].values(): t.pop("parts", None)
json.dump(d, open(p, "w"))' "$(SNAPS)/$(point)/SNAPSHOT.json"
  restore verify
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "record no expected contents"
}

test_verify_rejects_empty_and_malformed_manifests() {
  backup_once
  local o; o="$(app1_copy)/srv_app1/.owners"
  cp "$o" "$SANDBOX/owners.good"
  : > "$o"
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "srv_app1 .owners is empty"
  { cat "$SANDBOX/owners.good"; echo "root|0|f|data.txt"; } > "$o"
  restore verify
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "is malformed"
}

test_owner_paths_must_stay_inside_the_directory() {
  backup_once
  local d o bad; d="$(app1_copy)/srv_app1"; o="$d/.owners"
  cp "$o" "$SANDBOX/owners.good"
  mkdir -p "$SANDBOX/outside"; : > "$SANDBOX/outside/f"
  ln -s "$SANDBOX/outside" "$d/link"
  for bad in "../../x" "$SANDBOX/outside/f" "link/f" "link/."; do
    { cat "$SANDBOX/owners.good"; echo "65534|65534|f|$bad"; } > "$o"
    drill --target guest:app1
    assert_eq "$RC" 1 "drill: $bad"
    assert_file_contains "$SANDBOX/rout.log" "names a path outside the directory"
    : > "$FAKE_LOG"
    restore restore latest guest:app1 /srv/app1 --apply
    assert_eq "$RC" 1 "restore: $bad"
    assert_file_contains "$SANDBOX/rout.log" "names a path outside the directory"
    assert_eq "$(wc -l < "$FAKE_LOG")" 0 "remote calls for $bad"
  done
  assert_eq "$(stat -c %u "$SANDBOX/outside/f")" "$(id -u)"
  # A symlink that is itself listed is fine: it is never followed.
  { cat "$SANDBOX/owners.good"; echo "$(id -u)|$(id -g)|l|link"; } > "$o"
  restore verify
  assert_eq "$RC" 0 "$(cat "$SANDBOX/rout.log")"
}

test_owners_leaves_out_names_with_a_newline() {
  local src="$SANDBOX/src" nl=$'\n'
  mkdir -p "$src/sub" "$SANDBOX/dest"; : > "$src/sub/keep"; : > "$src/x${nl}0|0|f|sub"
  ( eval "$(sed -n '/^capture_owners() {/,/^}/p' "$REPO_DIR/scripts/backup-app-data.sh")"
    ssh_run() { bash -c "$3"; }
    warn() { echo "$*"; }
    LOG_FILE="$SANDBOX/cap.log"; capture_owners t - "$src" "$SANDBOX/dest" )
  assert_eq "$(cut -d'|' -f3,4 "$SANDBOX/dest/.owners" | sort | tr '\n' ' ')" "d| d|sub f|sub/keep "
}

# Real rsync and find: the copy and its manifest must leave out the same files.
test_trickplay_is_in_neither_the_copy_nor_the_manifest() {
  local src="$SANDBOX/src" dest="$SANDBOX/base/jf"
  mkdir -p "$src/data/data/trickplay/ab" "$src/other/trickplay" "$dest/data/data/trickplay/ab"
  : > "$src/data/data/trickplay/ab/0.jpg"; : > "$src/data/data/jellyfin.db"; : > "$src/other/trickplay/keep"
  : > "$dest/data/data/trickplay/ab/0.jpg"   # from before the exclusion
  ( eval "$(sed -n -e '/^copy_dir() {/,/^}/p' -e '/^capture_owners() {/,/^}/p' "$REPO_DIR/scripts/backup-app-data.sh")"
    ssh_run() { bash -c "$3"; }
    rsync() { "$REAL_RSYNC" "${@/#t:/}"; }
    ssh_cmd() { echo ssh; }; expect_part() { :; }; log() { :; }; warn() { echo "$*" >> "$SANDBOX/warned"; }
    DRY_RUN=false LOG_FILE="$SANDBOX/cap.log"; copy_dir t - "$src" "$SANDBOX/base" jf )
  [ ! -e "$SANDBOX/warned" ] || fail "$(cat "$SANDBOX/warned" "$SANDBOX/cap.log")"
  [ ! -e "$dest/data/data/trickplay" ] || fail "trickplay still in the copy"
  assert_eq "$(cut -d'|' -f4 "$dest/.owners" | sort)" "$(cd "$dest" && find . ! -name .owners -printf '%P\n' | sort)" "manifest matches the copy"
  [ -e "$dest/other/trickplay/keep" ] && [ -e "$dest/data/data/jellyfin.db" ] || fail "something else was left out"
}

test_drill_does_not_follow_a_symlinked_volumes_directory() {
  backup_once
  mkdir -p "$SANDBOX/elsewhere/v"; echo "65534|65534|d|" > "$SANDBOX/elsewhere/v/.owners"
  ln -s "$SANDBOX/elsewhere" "$(app1_copy)/volumes"
  drill --target guest:app1
  assert_eq "$RC" 1 "$(cat "$SANDBOX/rout.log")"
  assert_file_contains "$SANDBOX/rout.log" "volumes/v is reached through a symlink"
  assert_eq "$(stat -c %u "$SANDBOX/elsewhere/v")" "$(id -u)"
}

test_a_directory_source_named_like_sqlite_is_not_a_file() {
  backup_once
  local d; d="$(app1_copy)"
  mkdir -p "$d/sqlite_data"
  python3 -c 'import json,sys; p=sys.argv[1]; m=json.load(open(p)); m["targets"]["guest:app1"]["parts"].append("sqlite_data"); json.dump(m, open(p, "w"))' \
    "$(SNAPS)/$(point)/SNAPSHOT.json"
  restore verify
  assert_file_lacks "$SANDBOX/rout.log" "sqlite_data is recorded"
}

# A pg_target labelled like its guest makes the backup copy that guest while it
# runs. With `guest`, a database can live next to other stacks (VM 125).
test_database_on_a_shared_guest() {
  cp -r "$HOMELAB_INVENTORY_DIR" "$SANDBOX/inventory"
  export HOMELAB_INVENTORY_DIR="$SANDBOX/inventory"
  sed -i 's/{label: dbhost, /{label: appdb, guest: app2, /' "$HOMELAB_INVENTORY_DIR/backup.yml"
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$RC" 0 "backup ($(tail -3 "$SANDBOX/out.log"))"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' stop"
  assert_file_contains "$FAKE_LOG" "/srv/app2/compose.yaml' start"
  restore restore latest postgres:appdb
  assert_eq "$RC" 0 "($(cat "$SANDBOX/rout.log"))"
  assert_file_contains "$SANDBOX/rout.log" "root@192.0.2.20:/root/restore-appdb-"
  RC=0; python3 "$REPO_DIR/scripts/check-app-data-freshness.py" --vmid 901 > "$SANDBOX/fresh.log" 2>&1 || RC=$?
  assert_file_contains "$SANDBOX/fresh.log" "postgres:appdb"
  sed -i 's/guest: app2/guest: nope/' "$HOMELAB_INVENTORY_DIR/backup.yml"
  restore restore latest postgres:appdb
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/rout.log" "pg_target appdb (guest nope) matches no backup label"
}
