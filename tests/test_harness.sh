#!/usr/bin/env bash
# tests/run.sh itself: it must refuse to report success when it ran nothing
# or could not run (missing tools, unparsable or empty test files).

harness() { # args: test files; result in $RC and $SANDBOX/h.log
  RC=0
  bash "$REPO_DIR/tests/run.sh" "$@" > "$SANDBOX/h.log" 2>&1 || RC=$?
}

test_empty_and_unparsable_files_fail() {
  printf '#!/usr/bin/env bash\n# no tests here\n' > "$SANDBOX/test_empty.sh"
  printf 'test_x() {\n  if then\n}\n' > "$SANDBOX/test_broken.sh"
  printf 'test_ok() { true; }\n' > "$SANDBOX/test_fine.sh"
  harness "$SANDBOX/test_empty.sh" "$SANDBOX/test_broken.sh" "$SANDBOX/test_fine.sh"
  assert_eq "$RC" 1 "$(cat "$SANDBOX/h.log")"
  assert_file_contains "$SANDBOX/h.log" "test_empty.sh: defines no test_ function"
  assert_file_contains "$SANDBOX/h.log" "test_broken.sh: syntax error"
  assert_file_contains "$SANDBOX/h.log" "1 passed, 2 failed"
}

test_missing_tool_exits_2_before_running() {
  # A PATH with every required tool except flock.
  mkdir -p "$SANDBOX/minpath"
  for t in bash python3 git awk sed grep md5sum mktemp xargs timeout find tar sha256sum \
           cat head tail sort cut tr wc dirname basename rm mkdir nproc env ln chmod; do
    ln -sf "$(command -v "$t")" "$SANDBOX/minpath/$t"
  done
  printf 'test_ok() { true; }\n' > "$SANDBOX/test_fine.sh"
  RC=0
  PATH="$SANDBOX/minpath" "$SANDBOX/minpath/bash" "$REPO_DIR/tests/run.sh" "$SANDBOX/test_fine.sh" \
    > "$SANDBOX/h.log" 2>&1 || RC=$?
  assert_eq "$RC" 2 "$(cat "$SANDBOX/h.log")"
  assert_file_contains "$SANDBOX/h.log" "missing required tools: flock"
  assert_file_lacks "$SANDBOX/h.log" "passed"
}

test_failing_test_fails_the_run() {
  printf 'test_bad() { fail "deliberate"; }\n' > "$SANDBOX/test_bad.sh"
  harness "$SANDBOX/test_bad.sh"
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/h.log" "ASSERT: deliberate"
}
