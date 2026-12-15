#!/usr/bin/env bash
# Deploy the app-data backup runner code to its LXC (backup.runner, LXC 115)
# as an immutable, root-owned release, and point root's cron entry at it.
#
#   /opt/homelab/releases/<sha>/   scripts/ and inventory/{hosts,backup}.yml at one commit
#   /opt/homelab/current           the release cron runs (scripts/lib/release.sh)
#
# Only committed content is shipped (git archive), never uncommitted edits.
# The deploy holds the runner's backup lock, so it never runs during a backup
# (exit 75: try again later), and a backup never starts mid-deploy.
#
# Usage:
#   bash scripts/deploy-backup-runner.sh [--rev REV]
# Rollback:
#   bash scripts/deploy-backup-runner.sh --rev <previous sha>
#   (the previous sha is in /opt/homelab/previous on the runner)
#
# Exit codes: 0 deployed, 1 failed, 2 could not run, 75 a backup is running.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
rev=HEAD
while [ $# -gt 0 ]; do
  case "$1" in
    --rev) rev="${2:?--rev needs a revision}"; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
sha="$(git rev-parse --verify -q "$rev^{commit}")" || { echo "not a commit: $rev" >&2; exit 2; }

# The runner LXC and its Proxmox node: backup.runner (a guest name) in
# inventory/backup.yml, resolved through inventory/hosts.yml by the planner.
runner="$(python3 "$REPO_DIR/scripts/backup_plan.py" runner)" || exit 2
IFS=$'\t' read -r LXC_ID PVE_HOST _ _ <<< "$runner"
[ -n "${LXC_ID:-}" ] && [ -n "${PVE_HOST:-}" ] || { echo "cannot resolve the backup runner" >&2; exit 2; }

# The cron schedule is authoritative in inventory/backup.yml of the deployed commit.
SCHEDULE="$(git show "$sha:inventory/backup.yml" | python3 -c '
import sys, yaml
print((yaml.safe_load(sys.stdin) or {}).get("backup", {}).get("schedule", "0 4 * * *"))')"
[[ "$SCHEDULE" =~ ^[0-9*/,-]+(\ [0-9*/,-]+){4}$ ]] || { echo "bad backup.schedule: $SCHEDULE" >&2; exit 2; }
CRON_LINE="$SCHEDULE cd /opt/homelab/current && cd \"\$(pwd -P)\" && bash scripts/backup-app-data.sh >> /var/log/backup-app-data-cron.log 2>&1"
# The isolated restore drill (restore-app-data.sh drill): monthly, the 3rd at
# 05:30, after that night's backup. check-backup-runner-drift.sh expects the same.
DRILL_LINE="30 5 3 * * cd /opt/homelab/current && cd \"\$(pwd -P)\" && bash scripts/restore-app-data.sh drill >> /var/log/restore-drill-cron.log 2>&1"

# Runs as root inside the LXC, with the release tar on stdin. ROOT is unset on
# the runner; tests point it at a sandbox tree.
remote_script() {
  cat "$REPO_DIR/scripts/lib/release.sh"
  cat <<EOF
set -euo pipefail
R="\${ROOT:-}"
owner="\${JOBS_OWNER:-root}"
mkdir -p "\$R/root/.local/state/homelab-backup"
exec 9>"\$R/root/.local/state/homelab-backup/backup-app-data.lock"
if ! flock -n 9; then
  cat > /dev/null
  echo "a backup run holds the lock; nothing changed. Try again after it finishes." >&2
  exit 75
fi
release_install "\$R/opt/homelab" "$sha" "\$owner" 5
# The layout before releases: code unpacked straight into /opt/homelab. Safe
# to remove now: the backup lock is held and cron is switched below.
rm -rf "\$R/opt/homelab/scripts" "\$R/opt/homelab/config"
tmp="\$(mktemp)"
crontab -l 2>/dev/null | grep -v -e 'backup-app-data.sh' -e 'restore-app-data.sh drill' > "\$tmp" || true
printf '%s\n' '$CRON_LINE' '$DRILL_LINE' >> "\$tmp"
crontab "\$tmp"; rm -f "\$tmp"
crontab -l | grep -qxF '$CRON_LINE' || { echo "cron entry not in place" >&2; exit 1; }
crontab -l | grep -qxF '$DRILL_LINE' || { echo "drill cron entry not in place" >&2; exit 1; }
echo "cron: $CRON_LINE"
echo "cron: $DRILL_LINE"
EOF
}

echo "== Deploying backup runner $sha to LXC $LXC_ID =="
b64="$(remote_script | base64 -w0)"
rc=0
# What the runner reads: its scripts and the two inventory files the planner
# needs. An older commit (a rollback) may still carry config/hosts.yaml.
mapfile -t ship < <(git ls-tree --name-only "$sha" -- scripts inventory/hosts.yml inventory/backup.yml config/hosts.yaml)
git archive --format=tar "$sha" -- "${ship[@]}" \
  | ssh -o ConnectTimeout=5 "root@$PVE_HOST" "pct exec $LXC_ID -- bash -c 'eval \"\$(echo $b64 | base64 -d)\"'" \
  || rc=$?
case "$rc" in
  0) echo "OK: runner on LXC $LXC_ID runs $sha" ;;
  75) echo "NOT DEPLOYED: a backup is running on LXC $LXC_ID; try again later." >&2; exit 75 ;;
  *) echo "FAILED (exit $rc): check LXC $LXC_ID with scripts/check-backup-runner-drift.sh" >&2; exit 1 ;;
esac
