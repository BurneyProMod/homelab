#!/usr/bin/env bash
# scripts/list-shell-scripts.sh: `make lint` shellchecks every shell script,
# with or without a .sh name, tracked or new, and nothing else.

lint_repo() { # a throwaway git repo holding a copy of the lister
  R="$SANDBOX/repo"
  mkdir -p "$R/scripts" "$R/bin" "$R/docker"
  cp "$REPO_DIR/scripts/list-shell-scripts.sh" "$R/scripts/"
  git -C "$R" init -q
  printf '#!/usr/bin/env bash\necho hi\n' > "$R/bin/autostart"
  printf '#!/bin/sh\necho hi\n' > "$R/bin/fake"
  printf '#!/usr/bin/env python3\nprint(1)\n' > "$R/bin/tool"
  printf '#!/bin/bashful\n' > "$R/bin/notshell"
  printf 'echo\n' > "$R/bin/lib.sh"
  printf '#!/bin/bash\n' > "$R/docker/legacy"
  git -C "$R" add scripts bin/autostart bin/tool
}

test_finds_extensionless_and_new_scripts_only() {
  lint_repo
  "$R/scripts/list-shell-scripts.sh" | sort > "$SANDBOX/out"
  assert_eq "$(tr '\n' ' ' < "$SANDBOX/out")" "bin/autostart bin/fake bin/lib.sh scripts/list-shell-scripts.sh "
}

test_ignored_files_are_skipped() {
  lint_repo
  echo 'bin/fake' > "$R/.gitignore"
  "$R/scripts/list-shell-scripts.sh" > "$SANDBOX/out"
  assert_file_lacks "$SANDBOX/out" "bin/fake"
  assert_file_contains "$SANDBOX/out" "bin/autostart"
}

test_repo_list_covers_guest_autostart_and_fakes() {
  "$REPO_DIR/scripts/list-shell-scripts.sh" > "$SANDBOX/out"
  for f in iac/ansible/files/proxmox/homelab-guest-autostart tests/fakes/ssh tests/fakes/kubectl scripts/backup-app-data.sh; do
    assert_file_contains "$SANDBOX/out" "$f"
  done
  assert_file_lacks "$SANDBOX/out" "scripts/check-policy.py"
}
