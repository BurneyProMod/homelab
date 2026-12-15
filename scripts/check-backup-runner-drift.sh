#!/usr/bin/env bash
# Compare the LXC 115 backup runner code and cron entry against the repository.
# Exit 0 if no drift, 1 if differences are found, 2 if the runner could not
# be checked (unreachable, command failed): the result is then incomplete.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
# The runner LXC and its Proxmox node: backup.runner (a guest name) in
# config/hosts.yaml, resolved through the guest list.
# shellcheck source=scripts/lib-config.sh
source "$REPO_DIR/scripts/lib-config.sh"
RUNNER_NAME="$(cfg_backup | awk '{print $1}')" || exit 2
read -r LXC_ID PVE_HOST _ <<< "$(cfg_guest_named "$RUNNER_NAME")" || exit 2
[ -n "${LXC_ID:-}" ] && [ -n "${PVE_HOST:-}" ] || { echo "cannot resolve backup runner '$RUNNER_NAME'" >&2; exit 2; }
TARGET_DIR="/opt/homelab"
DRIFT=0
ERROR=0

# The cron schedule is authoritative in config/hosts.yaml.
SCHEDULE="$(python3 - "$REPO_DIR/config/hosts.yaml" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f) or {}
print(data.get("backup", {}).get("schedule", "0 4 * * *"))
PY
)"

lxc_run() {
  local cmd="$1" b64
  b64="$(printf '%s' "$cmd" | base64 -w0)"
  ssh -o ConnectTimeout=5 "root@$PVE_HOST" "pct exec $LXC_ID -- bash -c 'echo $b64 | base64 -d | bash'"
}

check_file() {
  local rel="$1"
  local local_path="$REPO_DIR/$rel"
  local remote_path="$TARGET_DIR/$rel"

  # ROOT is unset on the runner; tests point it at a sandbox tree.
  local rc=0 tmp
  lxc_run "test -f \${ROOT:-}$remote_path" || rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "DRIFT: $rel missing on LXC $LXC_ID ($remote_path)"
    DRIFT=1
    return
  elif [ "$rc" -ne 0 ]; then
    echo "ERROR: cannot check $rel on LXC $LXC_ID (exit $rc)"
    ERROR=1
    return
  fi

  tmp="$(mktemp)"
  if ! lxc_run "cat \${ROOT:-}$remote_path" > "$tmp"; then
    echo "ERROR: cannot read $rel on LXC $LXC_ID"
    ERROR=1
    rm -f "$tmp"
    return
  fi
  if ! diff -q "$local_path" "$tmp" >/dev/null 2>&1; then
    echo "DRIFT: $rel differs on LXC $LXC_ID"
    diff -u "$local_path" "$tmp" || true
    DRIFT=1
  else
    echo "OK: $rel on LXC $LXC_ID"
  fi
  rm -f "$tmp"
}

echo "== Checking LXC $LXC_ID backup runner =="

# Compare the runner code and inventory. These files contain no secrets.
for rel in scripts/*.sh scripts/*.py scripts/README.md config/hosts.yaml; do
  check_file "$rel"
done

# Cron must use the local copy at the configured schedule and must not use the
# NAS mirror.
if ! cron="$(lxc_run "crontab -l 2>/dev/null || true")"; then
  echo "ERROR: cannot read the crontab on LXC $LXC_ID"
  ERROR=1
else
  expected="$SCHEDULE bash $TARGET_DIR/scripts/backup-app-data.sh"
  if printf '%s\n' "$cron" | grep -Fq "$expected"; then
    echo "OK: cron uses $expected"
  else
    echo "DRIFT: cron does not use: $expected"
    DRIFT=1
  fi
  if printf '%s\n' "$cron" | grep -q "/mnt/synology/homelab/repo/scripts/backup-app-data.sh"; then
    echo "DRIFT: cron still uses the NAS mirror script"
    DRIFT=1
  fi
fi

# The local inventory must be readable and parseable by the runner.
rc=0
lxc_run "cd \${ROOT:-}$TARGET_DIR && python3 -c 'import yaml; d=yaml.safe_load(open(\"config/hosts.yaml\")); assert d.get(\"guests\"); assert d.get(\"backup\")'" || rc=$?
if [ "$rc" -eq 0 ]; then
  echo "OK: local config/hosts.yaml parses"
elif [ "$rc" -ne 1 ]; then
  echo "ERROR: cannot run the config/hosts.yaml check on LXC $LXC_ID (exit $rc)"
  ERROR=1
else
  echo "DRIFT: local config/hosts.yaml is unreadable or invalid"
  DRIFT=1
fi

if [ "$ERROR" -eq 1 ]; then
  echo "Check incomplete: see ERROR lines (exit 2, drift unknown)."
  exit 2
fi
if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for LXC $LXC_ID backup runner."
else
  echo "Drift detected. Run: bash scripts/deploy-backup-runner.sh"
  exit 1
fi
