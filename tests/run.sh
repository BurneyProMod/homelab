#!/usr/bin/env bash
# Run the offline regression tests: bash tests/run.sh [test_file ...]
# Every test runs in its own subshell and sandbox (tests/lib.sh). External
# commands (ssh, rsync, kubectl, ...) are fakes, so no test can reach a host.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO_DIR="$PWD"
export REPO_DIR

files=("$@")
[ ${#files[@]} -eq 0 ] && files=(tests/test_*.sh)

pass=0 fail=0 failed=()
for f in "${files[@]}"; do
  for t in $(bash -c "source tests/lib.sh; source '$f'; declare -F" | awk '$3 ~ /^test_/ {print $3}'); do
    if out="$(bash -c "source tests/lib.sh; source '$f'; sandbox_init; $t" 2>&1)"; then
      pass=$((pass + 1)); echo "ok   $f :: $t"
    else
      fail=$((fail + 1)); failed+=("$f :: $t"); echo "FAIL $f :: $t"
      printf '%s\n' "$out" | sed 's/^/     /'
    fi
  done
done
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
