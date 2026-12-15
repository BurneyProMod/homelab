#!/usr/bin/env bash
# scripts/deploy-backup-runner.sh and check-backup-runner-drift.sh against a
# sandbox LXC 115 (tests/fakes/ssh runs `pct exec` commands under
# $SANDBOX/lxc/115). Tests run unprivileged: JOBS_OWNER is the test user.

runner_setup() {
  L="$SANDBOX/lxc/115"
  mkdir -p "$L/opt/homelab/scripts" "$L/opt/homelab/config" "$SANDBOX/lxcbin"
  chmod 0755 "$SANDBOX" "$SANDBOX/lxc" "$L" "$L/opt"
  echo 'old layout' > "$L/opt/homelab/scripts/backup-app-data.sh"
  # crontab: kept in $ROOT/crontab
  cat > "$SANDBOX/lxcbin/crontab" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -l) cat "$ROOT/crontab" 2>/dev/null || { echo "no crontab for root" >&2; exit 1; } ;;
  *) cp "$1" "$ROOT/crontab" ;;
esac
EOF
  chmod +x "$SANDBOX/lxcbin/crontab"
  printf '15 3 * * * /usr/local/bin/other-job\n0 4 * * * bash /opt/homelab/scripts/backup-app-data.sh >> /var/log/x 2>&1\n' > "$L/crontab"
  export JOBS_OWNER; JOBS_OWNER="$(id -un)"
  HEAD_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"
}
deploy_runner() { RC=0; bash "$REPO_DIR/scripts/deploy-backup-runner.sh" "$@" > "$SANDBOX/r.log" 2>&1 || RC=$?; }
runner_drift() { RC=0; bash "$REPO_DIR/scripts/check-backup-runner-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?; }

test_deploy_installs_release_switches_cron_and_removes_old_layout() {
  runner_setup
  deploy_runner
  assert_eq "$RC" 0 "$(cat "$SANDBOX/r.log")"
  assert_eq "$(readlink "$L/opt/homelab/current")" "releases/$HEAD_SHA"
  [ -f "$L/opt/homelab/current/scripts/backup-app-data.sh" ] || fail "runner script missing"
  [ -f "$L/opt/homelab/current/inventory/backup.yml" ] || fail "inventory/backup.yml missing"
  [ -f "$L/opt/homelab/current/scripts/backup_snapshot.py" ] || fail "snapshot publisher missing"
  [ -f "$L/opt/homelab/current/scripts/backup_plan.py" ] || fail "backup_plan.py missing"
  [ ! -e "$L/opt/homelab/scripts" ] || fail "old layout left behind"
  assert_file_contains "$L/crontab" '15 3 * * * /usr/local/bin/other-job'
  assert_file_contains "$L/crontab" '0 4 * * * cd /opt/homelab/current && cd "$(pwd -P)" && bash scripts/backup-app-data.sh'
  assert_eq "$(grep -c backup-app-data "$L/crontab")" 1
  assert_file_contains "$L/crontab" '30 5 3 * * cd /opt/homelab/current && cd "$(pwd -P)" && bash scripts/restore-app-data.sh drill'
  assert_eq "$(grep -c 'restore-app-data.sh drill' "$L/crontab")" 1
  [ -z "$(find "$L/opt/homelab" ! -type l -perm /022)" ] || fail "writable by others"
}

test_deploy_refuses_while_a_backup_runs() {
  runner_setup
  mkdir -p "$L/root/.local/state/homelab-backup"
  exec 8>"$L/root/.local/state/homelab-backup/backup-app-data.lock"; flock -n 8
  deploy_runner
  assert_eq "$RC" 75 "$(cat "$SANDBOX/r.log")"
  assert_file_contains "$SANDBOX/r.log" "a backup is running on LXC 115"
  [ ! -e "$L/opt/homelab/current" ] || fail "release switched during a backup"
  assert_eq "$(cat "$L/opt/homelab/scripts/backup-app-data.sh")" "old layout"
  assert_file_contains "$L/crontab" 'bash /opt/homelab/scripts/backup-app-data.sh'
}

test_unreachable_runner_fails_without_claiming_success() {
  runner_setup
  touch "$SANDBOX/lxc-down-115"
  deploy_runner
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/r.log" "FAILED (exit 255)"
  assert_file_lacks "$SANDBOX/r.log" "OK:"
}

test_drift_check_after_deploy() {
  runner_setup
  deploy_runner
  assert_eq "$RC" 0 "$(cat "$SANDBOX/r.log")"
  runner_drift
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
  assert_file_contains "$SANDBOX/d.log" "OK: release owned by root, not writable by others"
  assert_file_contains "$SANDBOX/d.log" "OK: cron runs the restore drill"
  sed -i '/restore-app-data.sh drill/d' "$L/crontab"
  runner_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: cron does not run: 30 5 3 * *"
  chmod g+w "$L/opt/homelab/current/scripts/backup-app-data.sh"
  runner_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: files root runs are writable by others"
  # An older release on the runner is drift, not "unknown".
  deploy_runner --rev "$(git -C "$REPO_DIR" rev-parse HEAD~1)"
  runner_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: LXC 115 runs $(git -C "$REPO_DIR" rev-parse HEAD~1), HEAD is $HEAD_SHA"
}

test_rollback_to_previous_release() {
  runner_setup
  local prev; prev="$(git -C "$REPO_DIR" rev-parse HEAD~1)"
  deploy_runner --rev "$prev"
  assert_eq "$RC" 0 "$(cat "$SANDBOX/r.log")"
  deploy_runner
  assert_eq "$(cat "$L/opt/homelab/previous")" "$prev"
  deploy_runner --rev "$(cat "$L/opt/homelab/previous")"
  assert_eq "$RC" 0
  assert_eq "$(readlink "$L/opt/homelab/current")" "releases/$prev"
  [ -d "$L/opt/homelab/releases/$HEAD_SHA" ] || fail "newer release removed"
}
