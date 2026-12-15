#!/usr/bin/env bash
# Recovery points: staged, hard-linked (rsync --link-dest), retained 7 daily +
# 4 weekly. See the "Recovery points" section of scripts/backup-app-data.sh.

ORIG=("default Deployment web 1")
SNAPS() { echo "$NAS_ROOT/backups/homelab/snapshots"; }
snap_list() { find "$(SNAPS)" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort; }
newest() { snap_list | grep -v '^\.' | tail -1; }
manifest() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$(SNAPS)/$1/SNAPSHOT.json" "$2"; }
inode() { stat -c %i "$1"; }
# age_newest: move the newest point to an earlier day, so the same-day
# retention rule (newest point per day) does not prune it on the next run.
age_newest() { mv "$(SNAPS)/$(newest)" "$(SNAPS)/2000-01-01T000000"; echo 2000-01-01T000000; }

test_first_run_creates_a_complete_recovery_point() {
  k3s_state "${ORIG[@]}"
  run_backup
  assert_eq "$RC" 0 "exit code ($(tail -3 "$SANDBOX/out.log"))"
  assert_eq "$(snap_list | wc -l)" 1 "recovery points"
  s="$(newest)"
  assert_eq "$(manifest "$s" 'sorted(set(t["copy"] for t in d["targets"].values()))')" "['fresh']"
  assert_eq "$(cat "$(SNAPS)/$s/native/app1/srv_app1/data.txt")" v1
  [ -n "$(find "$(SNAPS)/$s/postgres/dbhost" -name 'cluster_*.sql')" ] || fail "dump missing from point"
  assert_eq "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["latest_snapshot"])' "$NAS_ROOT/backups/homelab/backup-status.json")" "$s"
}

test_unchanged_files_are_hard_links() {
  k3s_state "${ORIG[@]}"
  run_backup; a="$(age_newest)"
  run_backup; b="$(newest)"
  [ "$a" != "$b" ] || fail "second run reused the name $a"
  f=native/app1/srv_app1/data.txt
  assert_eq "$(inode "$(SNAPS)/$b/$f")" "$(inode "$(SNAPS)/$a/$f")" "inode"
}

test_changed_files_do_not_touch_older_points() {
  k3s_state "${ORIG[@]}"
  run_backup; a="$(age_newest)"
  echo v2 > "$SANDBOX/remote-content"
  run_backup; b="$(newest)"
  f=native/app1/srv_app1/data.txt
  assert_eq "$(cat "$(SNAPS)/$a/$f")" v1 "older point"
  assert_eq "$(cat "$(SNAPS)/$b/$f")" v2 "newer point"
}

test_failed_target_is_carried_from_the_previous_point() {
  k3s_state "${ORIG[@]}"
  run_backup; a="$(newest)"
  echo v2 > "$SANDBOX/remote-content"
  echo /srv/app1/ > "$SANDBOX/rsync-fail"
  run_backup; b="$(newest)"
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "rsync failed for /srv/app1"
  # The mirror holds the partial v2; the recovery point keeps the good v1.
  assert_eq "$(cat "$NAS_ROOT/backups/homelab/current/native/app1/srv_app1/data.txt")" v2 "mirror"
  assert_eq "$(cat "$(SNAPS)/$b/native/app1/srv_app1/data.txt")" v1 "recovery point"
  assert_eq "$(manifest "$b" 'd["targets"]["guest:app1"]')" "{'copy': 'carried', 'dir': 'native/app1', 'from': '$a', 'parts': ['srv_app1']}"
  assert_eq "$(manifest "$b" 'd["targets"]["guest:app2"]["copy"]')" fresh
}

test_failed_target_without_history_is_recorded_missing() {
  k3s_state "${ORIG[@]}"
  echo /srv/app1/ > "$SANDBOX/rsync-fail"
  run_backup
  s="$(newest)"
  assert_eq "$(manifest "$s" 'd["targets"]["guest:app1"]["copy"]')" missing
  [ ! -e "$(SNAPS)/$s/native/app1" ] || fail "partial mirror copied into the point"
}

test_leftover_staging_dirs_are_removed() {
  k3s_state "${ORIG[@]}"
  mkdir -p "$(SNAPS)/.partial-2000-01-01T000000/junk"
  run_backup
  assert_eq "$(snap_list | grep -c '^\.partial' || true)" 0 "staging dirs"
}

test_retention_keeps_7_daily_and_4_weekly() {
  k3s_state "${ORIG[@]}"
  python3 - "$(SNAPS)" <<'PY'
import datetime as dt, os, sys
d = dt.date(2000, 1, 1)
while d <= dt.date(2000, 2, 29):
    os.makedirs(f"{sys.argv[1]}/{d}T040000")
    d += dt.timedelta(days=1)
os.makedirs(f"{sys.argv[1]}/2000-02-29T120000")
PY
  run_backup
  assert_eq "$RC" 0 "exit code ($(tail -3 "$SANDBOX/out.log"))"
  today="$(newest)"
  expected="$(printf '%s\n' 2000-02-20T040000 2000-02-24T040000 2000-02-25T040000 2000-02-26T040000 \
    2000-02-27T040000 2000-02-28T040000 2000-02-29T120000 "$today")"
  assert_eq "$(snap_list)" "$expected" "kept points"
}

test_same_day_runs_keep_only_the_newest_point() {
  k3s_state "${ORIG[@]}"
  run_backup
  run_backup
  assert_eq "$(snap_list | wc -l)" 1 "points"
}

test_failed_point_creation_fails_the_run_and_keeps_old_points() {
  k3s_state "${ORIG[@]}"
  run_backup; a="$(newest)"
  chmod 555 "$(SNAPS)"
  run_backup
  chmod 755 "$(SNAPS)"
  assert_eq "$RC" 1 "exit code"
  assert_file_contains "$SANDBOX/out.log" "recovery point could not be created"
  assert_eq "$(snap_list)" "$a" "points"
}
