#!/usr/bin/env bash
# scripts/check-caddy-drift.sh and check-backup-runner-drift.sh exit codes:
# 0 clean, 1 drift, 2 when a node could not be checked (never "drift").
# tests/fakes/ssh runs `pct exec ID -- ...` locally with ROOT=$SANDBOX/lxc/ID.

caddy_tree() { # lxc_id: a node whose files equal what the checker expects
  local r="$SANDBOX/lxc/$1" src="$REPO_DIR/config/caddy"
  mkdir -p "$r/etc/caddy" "$r/usr/local/sbin" "$r/etc/systemd/system" "$r/etc/keepalived"
  cp "$src/Caddyfile" "$r/etc/caddy/Caddyfile"
  cp "$SANDBOX/caddy.env" "$r/etc/caddy/caddy.env"
  cp "$src/check_caddy.sh" "$src/crossroutes.sh" "$r/usr/local/sbin/"
  cp "$src/crossroute.service" "$r/etc/systemd/system/"
  mkdir -p "$r/etc/systemd/system/caddy.service.d"
  cp "$src/envfile.conf" "$r/etc/systemd/system/caddy.service.d/"
  # keepalived.conf: run the checker's own generator for this node
  CADDY_SRC="$src" bash -c "source '$REPO_DIR/scripts/lib/caddy-pair.sh'; load_caddy_pair; generate_keepalived $1" \
    > "$r/etc/keepalived/keepalived.conf"
}
caddy_drift() {
  RC=0; CADDY_SECRET_FILE="$SANDBOX/caddy.env" bash "$REPO_DIR/scripts/check-caddy-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
}
setup_caddy() { echo "X=1" > "$SANDBOX/caddy.env"; caddy_tree 101; caddy_tree 103; }

test_caddy_clean_is_0() {
  setup_caddy; caddy_drift
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
  assert_eq "$(grep -c '^OK' "$SANDBOX/d.log")" 14
  assert_eq "$(count_calls 'ssh ')" 14
}

test_caddy_changed_or_missing_file_is_1() {
  setup_caddy
  echo "# edited live" >> "$SANDBOX/lxc/103/etc/caddy/Caddyfile"
  rm "$SANDBOX/lxc/101/usr/local/sbin/crossroutes.sh"
  caddy_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: Caddyfile differs on LXC 103"
  assert_file_contains "$SANDBOX/d.log" "DRIFT: crossroutes.sh missing on LXC 101"
}

test_caddy_unreachable_node_is_2_not_drift() {
  setup_caddy; touch "$SANDBOX/lxc-down-101"
  caddy_drift
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "ERROR: cannot check Caddyfile on LXC 101 (exit 255)"
  assert_file_lacks "$SANDBOX/d.log" "DRIFT:"
  assert_eq "$(grep -c '^OK' "$SANDBOX/d.log")" 7   # LXC 103 still checked
}

test_caddy_secret_diff_is_not_printed() {
  setup_caddy; echo "X=secret-live-value" > "$SANDBOX/lxc/101/etc/caddy/caddy.env"
  caddy_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: caddy.env differs on LXC 101"
  assert_file_lacks "$SANDBOX/d.log" "secret-live-value"
}

runner_drift() {
  RC=0; bash "$REPO_DIR/scripts/check-backup-runner-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
}

test_runner_unreachable_is_2() {
  touch "$SANDBOX/lxc-down-115"
  runner_drift
  assert_eq "$RC" 2
  assert_file_lacks "$SANDBOX/d.log" "DRIFT:"
  assert_file_contains "$SANDBOX/d.log" "ERROR: cannot read the crontab on LXC 115"
}

runner_tree() { # a runner whose release and crontab equal HEAD
  local cur="$SANDBOX/lxc/115/opt/homelab/current"
  mkdir -p "$cur"
  git -C "$REPO_DIR" archive --format=tar HEAD -- scripts inventory/hosts.yml inventory/backup.yml | tar -x -C "$cur"
  git -C "$REPO_DIR" rev-parse HEAD > "$cur/REVISION"
  chmod -R go-w "$cur"
}

test_runner_reports_changed_missing_and_writable_files() {
  runner_tree; export JOBS_OWNER; JOBS_OWNER="$(id -un)"
  runner_drift
  assert_file_contains "$SANDBOX/d.log" "OK: the release on LXC 115 matches HEAD"
  assert_file_contains "$SANDBOX/d.log" "OK: release owned by root"
  local cur="$SANDBOX/lxc/115/opt/homelab/current"
  echo "# edited live" >> "$cur/scripts/backup-app-data.sh"
  rm "$cur/scripts/restore_checks.py"
  chmod g+w "$cur/scripts/lib-paths.sh"
  runner_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "DRIFT: scripts/backup-app-data.sh differs on LXC 115"
  assert_file_contains "$SANDBOX/d.log" "DRIFT: scripts/restore_checks.py missing on LXC 115"
  assert_file_contains "$SANDBOX/d.log" "writable by others"
  assert_file_contains "$SANDBOX/d.log" "scripts/lib-paths.sh"
}

test_runner_ignores_bytecode_its_own_runs_leave() {
  runner_tree; export JOBS_OWNER; JOBS_OWNER="$(id -un)"
  local cur="$SANDBOX/lxc/115/opt/homelab/current"
  mkdir -p "$cur/scripts/__pycache__"
  echo "x" > "$cur/scripts/__pycache__/backup_plan.cpython-313.pyc"
  chmod -R go-w "$cur/scripts/__pycache__"
  runner_drift
  assert_file_contains "$SANDBOX/d.log" "OK: the release on LXC 115 matches HEAD"
  assert_file_lacks "$SANDBOX/d.log" "__pycache__"
}

test_runner_reports_extra_files_and_symlinks_in_place_of_files() {
  runner_tree; export JOBS_OWNER; JOBS_OWNER="$(id -un)"
  local cur="$SANDBOX/lxc/115/opt/homelab/current"
  runner_drift   # a check leaves nothing behind in the release
  runner_drift
  assert_file_contains "$SANDBOX/d.log" "OK: the release on LXC 115 matches HEAD"
  echo "x" > "$cur/scripts/extra.sh"
  cp "$cur/scripts/lib-paths.sh" "$SANDBOX/same"
  ln -sfn "$SANDBOX/same" "$cur/scripts/lib-paths.sh"
  chmod go-w "$cur/scripts/extra.sh"
  runner_drift
  assert_eq "$RC" 1 "$(cat "$SANDBOX/d.log")"
  assert_file_contains "$SANDBOX/d.log" "DRIFT: scripts/extra.sh on LXC 115 is not part of HEAD"
  assert_file_contains "$SANDBOX/d.log" "DRIFT: scripts/lib-paths.sh is a different kind of file"
}

test_runner_file_that_cannot_be_read_is_2() {
  runner_tree; export JOBS_OWNER; JOBS_OWNER="$(id -un)"
  local shim="$SANDBOX/shim" real; real="$(command -v sha256sum)"
  mkdir -p "$shim"
  printf '#!/bin/sh\ncase "$PWD $*" in */lxc/*lib-paths.sh) exit 1 ;; esac\nexec %s "$@"\n' "$real" > "$shim/sha256sum"
  chmod +x "$shim/sha256sum"
  RC=0; PATH="$shim:$PATH" bash "$REPO_DIR/scripts/check-backup-runner-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
  assert_eq "$RC" 2 "$(cat "$SANDBOX/d.log")"
  assert_file_contains "$SANDBOX/d.log" "ERROR: cannot read scripts/lib-paths.sh"
  assert_file_lacks "$SANDBOX/d.log" "DRIFT: scripts/lib-paths.sh"
}

test_audit_compare_crash_is_2_not_drift() {
  mkdir -p "$SANDBOX/raw"   # evidence missing: compare.py cannot read it
  RC=0; python3 "$REPO_DIR/scripts/audit/compare.py" "$SANDBOX/raw" > "$SANDBOX/c.log" 2>&1 || RC=$?
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/c.log" "FileNotFoundError"
}
