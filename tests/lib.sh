#!/usr/bin/env bash
# Test helpers: a throwaway sandbox with fake external commands first on PATH.
# Nothing here may contact a real host: the fakes record their arguments in
# $FAKE_LOG and answer from files in $SANDBOX.

set -euo pipefail

sandbox_init() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/homelab-test.XXXXXX")"
  trap 'rm -rf "$SANDBOX"' EXIT
  mkdir -p "$SANDBOX/bin" "$SANDBOX/home" "$SANDBOX/nas" "$SANDBOX/state"
  local f
  for f in "$REPO_DIR"/tests/fakes/*; do
    ln -s "$f" "$SANDBOX/bin/$(basename "$f")"
  done
  # Block any other network client outright.
  for f in scp sftp curl wget nc ncat telnet pct pvesh ansible ansible-playbook docker; do
    printf '#!/bin/sh\necho "BLOCKED in tests: %s $*" >&2\nexit 99\n' "$f" > "$SANDBOX/bin/$f"
    chmod +x "$SANDBOX/bin/$f"
  done
  export SANDBOX FAKE_LOG="$SANDBOX/calls.log"
  export PATH="$SANDBOX/bin:/usr/bin:/bin"
  export HOME="$SANDBOX/home"
  export NAS_ROOT="$SANDBOX/nas"
  export HOMELAB_INVENTORY_DIR="$REPO_DIR/tests/fixtures/inventory"
  export CADDY_INVENTORY="$REPO_DIR/tests/fixtures/inventory-edge.yml"
  export BACKUP_LOG_FILE="$SANDBOX/backup.log"
  export BACKUP_STATE_DIR="$SANDBOX/state"
  export K3S_WAIT_TIMEOUT=2 K3S_POLL_INTERVAL=0 K3S_LEASE_WAIT=2
  : > "$FAKE_LOG"
  # Refuse to run if a real ssh would be picked up.
  [ "$(command -v ssh)" = "$SANDBOX/bin/ssh" ] || { echo "fake ssh not first on PATH" >&2; exit 1; }
}

# local_ansible_cfg: an ansible.cfg in $SANDBOX for plays against localhost.
# The inventory is a real file ("localhost," in ansible.cfg is read as a path),
# and an inventory that does not parse is fatal, as in iac/ansible/ansible.cfg.
local_ansible_cfg() {
  printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' "$(command -v python3)" > "$SANDBOX/hosts.ini"
  cat > "$SANDBOX/ansible.cfg" <<EOF
[defaults]
inventory = $SANDBOX/hosts.ini
roles_path = $REPO_DIR/iac/ansible/roles
collections_path = $REPO_DIR/iac/ansible/collections
localhost_warning = False
[inventory]
unparsed_is_failed = True
EOF
}

# k3s_state: write the fake cluster's workloads ("ns Kind name replicas").
k3s_state() { printf '%s\n' "$@" > "$SANDBOX/k3s.state"; }
# k3s_replicas NAME / k3s_field NAME PYEXPR: read the fake cluster (o = object).
k3s_field() {
  python3 - "$1" "$2" <<'PY'
import json, os, sys
st = json.load(open(os.environ["SANDBOX"] + "/k3s.json"))
o = next(o for o in st["objects"] if o["metadata"]["name"] == sys.argv[1])
print(eval(sys.argv[2]))
PY
}
k3s_replicas() { k3s_field "$1" 'o["spec"]["replicas"]'; }
k3s_marks() { # names of objects still carrying a backup annotation
  python3 -c 'import json,os; st=json.load(open(os.environ["SANDBOX"]+"/k3s.json")); print(" ".join(o["metadata"]["name"] for o in st["objects"] if any(k.startswith("homelab.burney.network/") for k in (o["metadata"].get("annotations") or {}))))'
}

fail() { echo "ASSERT: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "${3:-} expected '$2', got '$1'"; }
assert_file_contains() { grep -qF -- "$2" "$1" || fail "'$2' not in $1"; }
assert_file_lacks() { ! grep -qF -- "$2" "$1" || fail "'$2' unexpectedly in $1"; }
count_rsync() { grep -c "^rsync .*$1" "$FAKE_LOG" || true; }
count_calls() { grep -cF -- "$1" "$FAKE_LOG" || true; }

# run_backup ARGS...: run the backup script, store its exit code in $RC.
run_backup() {
  RC=0
  bash "$REPO_DIR/scripts/backup-app-data.sh" "$@" > "$SANDBOX/out.log" 2>&1 || RC=$?
}
