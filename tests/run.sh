#!/usr/bin/env bash
# Run the offline regression tests: bash tests/run.sh [test_file ...]
# Every test runs in its own subshell and sandbox (tests/lib.sh). External
# commands (ssh, rsync, kubectl, ...) are fakes, so no test can reach a host.
# Tests run in parallel (TEST_JOBS, default: number of CPUs).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO_DIR="$PWD"
export REPO_DIR

files=("$@")
[ ${#files[@]} -eq 0 ] && files=(tests/test_*.sh)

RESULTS="$(mktemp -d)"
trap 'rm -rf "$RESULTS"' EXIT
export RESULTS

# One line per test: "<file> <function>".
for f in "${files[@]}"; do
  bash -c "source tests/lib.sh; source '$f'; declare -F" | awk -v f="$f" '$3 ~ /^test_/ {print f, $3}'
done > "$RESULTS/list"

run_one() {
  local f="$1" t="$2" id rc=0
  id="$(printf '%s' "$f::$t" | md5sum | cut -c1-16)"
  bash -c "source tests/lib.sh; source '$f'; sandbox_init; $t" > "$RESULTS/$id.out" 2>&1 || rc=$?
  echo "$rc" > "$RESULTS/$id.rc"
}
export -f run_one

xargs -P "${TEST_JOBS:-$(nproc)}" -L 1 bash -c 'run_one "$0" "$1"' < "$RESULTS/list"

pass=0 fail=0
while read -r f t; do
  id="$(printf '%s' "$f::$t" | md5sum | cut -c1-16)"
  if [ "$(cat "$RESULTS/$id.rc" 2>/dev/null)" = 0 ]; then
    pass=$((pass + 1)); echo "ok   $f :: $t"
  else
    fail=$((fail + 1)); echo "FAIL $f :: $t"
    sed 's/^/     /' "$RESULTS/$id.out"
  fi
done < "$RESULTS/list"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
