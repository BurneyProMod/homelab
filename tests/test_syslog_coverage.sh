#!/usr/bin/env bash
# scripts/check-syslog-coverage.py: current, stale, missing and excluded senders.

coverage() {
  RC=0
  python3 "$REPO_DIR/scripts/check-syslog-coverage.py" "$@" > "$SANDBOX/coverage.log" 2>&1 || RC=$?
}

test_current_logs_pass() {
  mkdir -p "$SANDBOX/nas/hosts/burndev" "$SANDBOX/nas/hosts/caddy-101"
  echo current > "$SANDBOX/nas/hosts/burndev/systemd.log"
  echo current > "$SANDBOX/nas/hosts/caddy-101/caddy.log"
  touch -d '@2000000000' "$SANDBOX/nas/hosts/burndev/systemd.log" "$SANDBOX/nas/hosts/caddy-101/caddy.log"
  coverage --logs-root "$SANDBOX/nas" --senders burndev,lxc-101 --now 2000000000 --max-age-hours 1
  assert_eq "$RC" 0 "$(cat "$SANDBOX/coverage.log")"
  assert_file_contains "$SANDBOX/coverage.log" "OK burndev"
  assert_file_contains "$SANDBOX/coverage.log" "OK lxc-101"
  assert_file_contains "$SANDBOX/coverage.log" "SUMMARY expected=2 findings=0"
}

test_stale_and_missing_logs_fail() {
  mkdir -p "$SANDBOX/nas/hosts/burndev"
  echo old > "$SANDBOX/nas/hosts/burndev/systemd.log"
  touch -d '2020-01-01 UTC' "$SANDBOX/nas/hosts/burndev/systemd.log"
  coverage --logs-root "$SANDBOX/nas" --senders burndev,lxc-101 --now 2000000000
  assert_eq "$RC" 1 "$(cat "$SANDBOX/coverage.log")"
  assert_file_contains "$SANDBOX/coverage.log" "STALE burndev"
  assert_file_contains "$SANDBOX/coverage.log" "MISSING lxc-101"
  assert_file_contains "$SANDBOX/coverage.log" "SUMMARY expected=2 findings=2"
}

test_full_set_names_explicit_exclusions() {
  coverage --logs-root "$SANDBOX/nas" --now 2000000000
  assert_eq "$RC" 1 "$(cat "$SANDBOX/coverage.log")"
  assert_file_contains "$SANDBOX/coverage.log" "EXCLUDED lxc-102"
  assert_file_contains "$SANDBOX/coverage.log" "EXCLUDED lxc-104"
  assert_file_contains "$SANDBOX/coverage.log" "EXCLUDED tvpc"
  assert_file_contains "$SANDBOX/coverage.log" "SUMMARY expected=22 findings=22"
}
