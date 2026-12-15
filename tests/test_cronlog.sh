#!/usr/bin/env bash
# scripts/lib/cronlog.sh: cron output kept, exit status kept, size bounded.

cronlog() { RC=0; bash "$REPO_DIR/scripts/lib/cronlog.sh" "$@" || RC=$?; }

test_output_and_exit_status_are_kept() {
  cronlog "$SANDBOX/logs/job.log" sh -c 'echo did a thing; echo oops >&2; exit 3'
  assert_eq "$RC" 3
  assert_file_contains "$SANDBOX/logs/job.log" "start: sh -c"
  assert_file_contains "$SANDBOX/logs/job.log" "did a thing"
  assert_file_contains "$SANDBOX/logs/job.log" "oops"
  assert_file_contains "$SANDBOX/logs/job.log" "exit 3"
}

test_quiet_logs_only_output_or_failure() {
  cronlog -q "$SANDBOX/q.log" true
  assert_eq "$RC" 0
  [ ! -e "$SANDBOX/q.log" ] || fail "quiet success was logged"
  cronlog -q "$SANDBOX/q.log" false
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/q.log" "exit 1"
}

test_rotates_by_size_and_keeps_a_bounded_number() {
  local i
  for i in 1 2 3 4 5 6; do
    CRONLOG_MAX_BYTES=10 CRONLOG_KEEP=3 cronlog "$SANDBOX/r.log" echo "run $i"
  done
  assert_file_contains "$SANDBOX/r.log" "run 6"
  assert_file_contains "$SANDBOX/r.log.1" "run 5"
  assert_file_contains "$SANDBOX/r.log.3" "run 3"
  [ ! -e "$SANDBOX/r.log.4" ] || fail "kept more than CRONLOG_KEEP"
}

test_cron_files_log_through_cronlog() {
  local f
  for f in "$REPO_DIR"/iac/backup/*.cron; do
    if grep -vE '^\s*(#|$)' "$f" | grep -q '/dev/null'; then fail "$f discards output"; fi
    grep -vE '^\s*(#|$)' "$f" | grep -qv 'scripts/lib/cronlog.sh' && fail "$f: a job bypasses cronlog.sh"
  done
  true
}
