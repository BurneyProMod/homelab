#!/usr/bin/env bash
# Print every shell script in the repo, for `make lint` (shellcheck): tracked
# or new (not ignored) files named *.sh or whose first line is an sh, bash or
# dash shebang, so extensionless scripts (homelab-guest-autostart,
# tests/fakes/*) are linted without a hand-kept list. docker/ at the root is
# untracked legacy runtime data and is skipped.
set -euo pipefail
cd "$(dirname "$0")/.."
git ls-files -co --exclude-standard -- ':!docker/' | while IFS= read -r f; do
  [ -f "$f" ] || continue
  case $f in
    *.sh) echo "$f" ;;
    *) head -n1 "$f" | grep -qE '^#!.*(/|env )(ba|da)?sh( |$)' && echo "$f" ;;
  esac
done
