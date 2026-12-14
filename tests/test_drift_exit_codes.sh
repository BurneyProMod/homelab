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
  assert_eq "$(grep -c '^OK' "$SANDBOX/d.log")" 12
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
  assert_eq "$(grep -c '^OK' "$SANDBOX/d.log")" 6   # LXC 103 still checked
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

test_audit_compare_crash_is_2_not_drift() {
  mkdir -p "$SANDBOX/raw"   # evidence missing: compare.py cannot read it
  RC=0; python3 "$REPO_DIR/scripts/audit/compare.py" "$SANDBOX/raw" > "$SANDBOX/c.log" 2>&1 || RC=$?
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/c.log" "FileNotFoundError"
}

servarr_drift() {
  RC=0; SERVARR_LIVE_DIR="$SANDBOX/servarr" bash "$REPO_DIR/scripts/check-servarr-drift.sh" > "$SANDBOX/d.log" 2>&1 || RC=$?
}
setup_servarr() {
  mkdir -p "$SANDBOX/servarr" "$HOME/.secrets"
  cp "$REPO_DIR/iac/docker/burndev/servarr/compose.yaml" "$SANDBOX/servarr/docker-compose.yaml"
  echo "K=1" > "$HOME/.secrets/docker-servarr.env"
  cp "$HOME/.secrets/docker-servarr.env" "$SANDBOX/servarr/.env"
}

test_servarr_exit_codes() {
  setup_servarr; servarr_drift
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
  echo "K=2" > "$SANDBOX/servarr/.env"; servarr_drift
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "make deploy-stacks HOST=burndev STACK=servarr"
  # unreadable live file or missing secrets: could not check, never "drift"
  chmod 000 "$SANDBOX/servarr/.env"; servarr_drift
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "cannot compare"
  chmod 600 "$SANDBOX/servarr/.env"; rm "$HOME/.secrets/docker-servarr.env"; servarr_drift
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "cannot read"
}
