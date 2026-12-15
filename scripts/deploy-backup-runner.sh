#!/usr/bin/env bash
# Deploy the app-data backup runner code to LXC 115 (operations) so the cron
# job no longer depends on the NAS mirror at /mnt/synology/homelab/repo.
#
# Usage:
#   bash scripts/deploy-backup-runner.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
PVE_HOST="pve-core"
LXC_ID="115"
TARGET_DIR="/opt/homelab"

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

echo "== Deploying backup runner to LXC $LXC_ID =="

# Ensure the local target exists.
lxc_run "mkdir -p $TARGET_DIR/scripts $TARGET_DIR/config"

# Copy the runner code and inventory. No secrets are included.
FILES=(scripts/*.sh scripts/*.py scripts/README.md config/hosts.yaml)
tar -C "$REPO_DIR" -cf - "${FILES[@]}" \
  | ssh -o ConnectTimeout=5 "root@$PVE_HOST" "pct exec $LXC_ID -- tar -C $TARGET_DIR -xf -"

lxc_run "chown -R root:root $TARGET_DIR && chmod -R u+rwX,go+rX $TARGET_DIR"

# Replace the cron entry with one that uses the local copy. Preserve any other
# crontab lines and keep the configured schedule.
lxc_run "tmp=\$(mktemp); crontab -l 2>/dev/null | grep -v 'backup-app-data.sh' > \"\$tmp\" || true; echo '$SCHEDULE bash $TARGET_DIR/scripts/backup-app-data.sh >> /var/log/backup-app-data-cron.log 2>&1' >> \"\$tmp\"; crontab \"\$tmp\"; rm -f \"\$tmp\""

echo "OK: deployed to $TARGET_DIR and updated cron."
echo "Cron entry: $SCHEDULE bash $TARGET_DIR/scripts/backup-app-data.sh"
