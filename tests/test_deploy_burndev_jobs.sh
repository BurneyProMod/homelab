#!/usr/bin/env bash
# scripts/deploy-burndev-jobs.sh: root's cron jobs run from an immutable,
# root-owned release, never from the user's checkout. The tests run
# unprivileged, so JOBS_OWNER is the test user and paths live in $SANDBOX.

jobs_setup() {
  R="$SANDBOX/repo"
  mkdir -p "$R/scripts/lib" "$R/inventory" "$R/config" "$R/iac/backup"
  cp "$REPO_DIR/scripts/deploy-burndev-jobs.sh" "$R/scripts/"; cp "$REPO_DIR/scripts/lib/release.sh" "$R/scripts/lib/"
  echo 'echo metrics v1' > "$R/scripts/backup-metrics.sh"
  echo 'hosts: {}' > "$R/inventory/hosts.yml"
  echo 'x: 1' > "$R/config/example.yml"
  echo '*/5 * * * * root cd /opt/homelab/current && cd "$(pwd -P)" && bash scripts/backup-metrics.sh' > "$R/iac/backup/backup-metrics.cron"
  echo '30 4 * * * root cd /opt/homelab/current && cd "$(pwd -P)" && bash scripts/backup-burndev-config.sh' > "$R/iac/backup/burndev-config.cron"
  git -C "$R" init -q && git -C "$R" add -A && git -C "$R" -c user.name=t -c user.email=t@t commit -qm v1
  mkdir -p "$SANDBOX/opt" "$SANDBOX/cron.d"
  chmod 0755 "$SANDBOX" "$SANDBOX/opt"
  JOBS_OWNER="$(id -un)"
  export JOBS_ROOT="$SANDBOX/opt/homelab" CRON_DIR="$SANDBOX/cron.d" JOBS_OWNER \
         JOBS_LOCK_FILE="$SANDBOX/jobs.lock"
}
commit() { git -C "$R" add -A && git -C "$R" -c user.name=t -c user.email=t@t commit -qm "$1"; git -C "$R" rev-parse HEAD; }
jobs() { RC=0; bash "$R/scripts/deploy-burndev-jobs.sh" "$@" > "$SANDBOX/j.log" 2>&1 || RC=$?; }
current() { readlink "$JOBS_ROOT/current"; }

test_apply_installs_committed_release_and_cron_files_from_it() {
  jobs_setup
  local v1; v1="$(git -C "$R" rev-parse HEAD)"
  echo 'echo UNCOMMITTED' > "$R/scripts/backup-metrics.sh"   # must not be installed
  jobs --apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/j.log")"
  assert_eq "$(current)" "releases/$v1"
  assert_eq "$(cat "$JOBS_ROOT/current/scripts/backup-metrics.sh")" "echo metrics v1"
  assert_eq "$(cat "$JOBS_ROOT/current/REVISION")" "$v1"
  cmp -s "$JOBS_ROOT/current/iac/backup/backup-metrics.cron" "$CRON_DIR/homelab-backup-metrics" || fail "cron file not from release"
  [ -e "$CRON_DIR/homelab-burndev-config" ] || fail "burndev-config cron missing"
  [ -z "$(find "$JOBS_ROOT" -perm /022 ! -type l)" ] || fail "group/world-writable file installed"
  jobs --check
  assert_eq "$RC" 0 "$(cat "$SANDBOX/j.log")"
}

test_check_reports_drift() {
  jobs_setup
  jobs --check
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/j.log" "not installed"
  jobs --apply
  echo 'echo metrics v2' > "$R/scripts/backup-metrics.sh"; commit v2 >/dev/null
  jobs --check
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/j.log" "installed "
  jobs --apply
  echo "* * * * * root evil" >> "$CRON_DIR/homelab-backup-metrics"
  jobs --check
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/j.log" "homelab-backup-metrics differs from the installed release"
  jobs --apply   # reinstalls the cron file
  chmod g+w "$JOBS_ROOT/current/scripts/backup-metrics.sh"
  jobs --check
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/j.log" "backup-metrics.sh ("
}

test_apply_refuses_unsafe_parent_and_wrong_user() {
  jobs_setup
  chmod 0777 "$SANDBOX/opt"
  jobs --apply
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/j.log" "unsafe parent directories"
  assert_file_contains "$SANDBOX/j.log" "$SANDBOX/opt (mode 777)"
  [ ! -e "$JOBS_ROOT/current" ] || fail "installed under an unsafe parent"
  chmod 0755 "$SANDBOX/opt"
  JOBS_OWNER=root jobs --apply
  assert_eq "$RC" 2; assert_file_contains "$SANDBOX/j.log" "must run as root"
}

test_concurrent_apply_is_refused() {
  jobs_setup
  exec 8>"$JOBS_LOCK_FILE"; flock -n 8
  jobs --apply
  assert_eq "$RC" 75; assert_file_contains "$SANDBOX/j.log" "another deploy-burndev-jobs is running"
  [ ! -e "$JOBS_ROOT/current" ] || fail "installed while locked"
}

test_switch_keeps_old_release_for_running_jobs_and_rollback() {
  jobs_setup
  local v1 v2
  v1="$(git -C "$R" rev-parse HEAD)"
  jobs --apply
  # A job that started on v1 resolved its directory once (cd "$(pwd -P)").
  local running; running="$(cd "$JOBS_ROOT/current" && pwd -P)"
  echo 'echo metrics v2' > "$R/scripts/backup-metrics.sh"; v2="$(commit v2)"
  jobs --apply
  assert_eq "$(current)" "releases/$v2"
  assert_eq "$(cat "$running/scripts/backup-metrics.sh")" "echo metrics v1"
  assert_eq "$(cat "$JOBS_ROOT/previous")" "$v1"
  jobs --apply --rev "$v1"
  assert_eq "$RC" 0 "$(cat "$SANDBOX/j.log")"
  assert_eq "$(current)" "releases/$v1"
  assert_eq "$(cat "$JOBS_ROOT/previous")" "$v2"
}

test_old_releases_are_pruned_but_current_and_previous_kept() {
  jobs_setup
  local first; first="$(git -C "$R" rev-parse HEAD)"
  jobs --apply
  local i
  for i in 2 3 4; do
    echo "echo v$i" > "$R/scripts/backup-metrics.sh"; commit "v$i" >/dev/null
    touch -d "-$((10 - i)) min" "$JOBS_ROOT/releases/"* 2>/dev/null || true
    KEEP_RELEASES=1 jobs --apply
    assert_eq "$RC" 0 "$(cat "$SANDBOX/j.log")"
  done
  assert_eq "$(ls "$JOBS_ROOT/releases" | wc -l)" 2 "current + previous"
  [ ! -e "$JOBS_ROOT/releases/$first" ] || fail "oldest release not pruned"
}

test_root_cron_files_never_run_from_a_user_checkout() {
  local f line
  for f in "$REPO_DIR"/iac/backup/*.cron; do
    while read -r line; do
      case "$line" in '#'*|'') continue ;; esac
      # Field 6 is the user in /etc/cron.d files.
      [ "$(awk '{print $6}' <<< "$line")" = root ] || continue
      grep -q 'cd /opt/homelab/current && cd "$(pwd -P)" &&' <<< "$line" || fail "$f: root job not pinned: $line"
      ! grep -q '/home/' <<< "$line" || fail "$f: root job reads /home: $line"
    done < "$f"
  done
}
