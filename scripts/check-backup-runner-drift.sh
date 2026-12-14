#!/usr/bin/env bash
# Compare the LXC 115 backup runner code and cron entry against the repository.
# Exit 0 if no drift, exit 1 if differences are found.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
PVE_HOST="pve-core"
LXC_ID="115"
TARGET_DIR="/opt/homelab"
DRIFT=0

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

  if ! lxc_run "test -f $remote_path"; then
    echo "DRIFT: $rel missing on LXC $LXC_ID ($remote_path)"
    DRIFT=1
    return
  fi

  local tmp
  tmp="$(mktemp)"
  lxc_run "cat $remote_path" > "$tmp"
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
cron="$(lxc_run "crontab -l 2>/dev/null || true")"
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

# The local inventory must be readable and parseable by the runner.
if lxc_run "cd $TARGET_DIR && python3 -c 'import yaml; d=yaml.safe_load(open(\"config/hosts.yaml\")); assert d.get(\"guests\"); assert d.get(\"backup\")'"; then
  echo "OK: local config/hosts.yaml parses"
else
  echo "DRIFT: local config/hosts.yaml is unreadable or invalid"
  DRIFT=1
fi

if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for LXC $LXC_ID backup runner."
else
  echo "Drift detected. Run: bash scripts/deploy-backup-runner.sh"
  exit 1
fi
