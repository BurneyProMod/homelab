#!/usr/bin/env bash
set -euo pipefail
#
# Collect backup freshness metrics and expose them via the node-exporter
# textfile collector on burndev.
#
# This script is intentionally read-only with respect to backup archives. It
# inspects the NAS backup tree (mounted on burndev at /mnt/syn) and writes one
# .prom file to /var/lib/node-exporter/textfile_collector/ for Prometheus to
# scrape.
#
# Sources monitored:
#   - app-data backup (status written by scripts/backup-app-data.sh)
#   - Proxmox vzdump per node
#   - burndev host configuration backup
#   - kwsdisplay/Grafana configuration backups
#   - Home Assistant backups
#   - NAS backup storage capacity
#   - the sampled restore drill (restore-app-data.sh drill, monthly on the
#     runner): homelab_restore_test_* says when a drill last passed and that
#     it sampled 1 of N targets. It is not a verification of every backup.
#
# Each job reports one state (homelab_backup_state{job,state} is 1 for
# exactly one of these):
#   ok       the latest backup is recent and complete
#   failed   the latest attempt ran but failed or missed expected targets
#   stale    no success within THRESHOLD_DAILY (or never)
#   unknown  the evidence could not be read (NAS not mounted, bad status file)
# A job that disappears entirely is "missing": the Grafana rule
# backup-missing lists the jobs this script must emit (tests check both).
# last_success_seconds is the real time of the last good backup; it is not
# zeroed when the job goes stale.
#
# The metrics file is replaced atomically, and only after a complete run: if
# the script fails part-way the previous file stays and
# homelab_backup_collector_last_run_seconds stops advancing.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
INVENTORY="${INVENTORY:-$REPO_DIR/inventory/hosts.yml}"

# Allow override for testing / non-burndev hosts.
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node-exporter/textfile_collector}"
PROM_FILE="$TEXTFILE_DIR/homelab_backup.prom"
mkdir -p "$TEXTFILE_DIR"
TMP_FILE="$(mktemp "$TEXTFILE_DIR/.homelab_backup.prom.XXXXXX")"
trap 'rm -f "$TMP_FILE"' EXIT
# The NAS tree all evidence comes from. If it is not there, every job is
# "unknown" rather than failed: an unmounted share says nothing about backups.
NAS_OK=1
[ -d "$NAS_ROOT/backups" ] || NAS_OK=0

NOW_EPOCH="$(date +%s)"
HOSTNAME="$(hostname -s)"

# Thresholds (seconds). Backups are expected every 24h; allow a few hours of
# scheduling slack before alerting.
THRESHOLD_DAILY="${THRESHOLD_DAILY:-$((28 * 3600))}"

# Helper: append a Prometheus metric line to the temporary file.
# Every metric gets a `host` label; additional labels are appended.
metric() {
  local name="$1" labels="$2" value="$3"
  if [ -n "$labels" ]; then
    echo "$name{host=\"$HOSTNAME\",$labels} $value" >> "$TMP_FILE"
  else
    echo "$name{host=\"$HOSTNAME\"} $value" >> "$TMP_FILE"
  fi
}

# Helper: the per-job series. Args: job state last_success last_attempt
report() {
  local job="$1" state="$2" st
  metric homelab_backup_last_success_seconds "job=\"$job\"" "$3"
  metric homelab_backup_last_attempt_seconds "job=\"$job\"" "$4"
  metric homelab_backup_success "job=\"$job\"" "$([ "$state" = ok ] && echo 1 || echo 0)"
  for st in ok failed stale unknown; do
    metric homelab_backup_state "job=\"$job\",state=\"$st\"" "$([ "$state" = "$st" ] && echo 1 || echo 0)"
  done
}

fresh() { [ "${1:-0}" -gt 0 ] && [ "$((NOW_EPOCH - $1))" -lt "$THRESHOLD_DAILY" ]; }

# Helper: vzdump coverage for a node, by VMID identity: a guest counts as
# completed only if one of ITS archives is recent. Archives of other VMIDs
# (removed or migrated guests) never make up for a missing one (fixed
# 2026-12-12; this compared counts before).
# Args: node_name backup_dir expected_vmid_list
vzdump_metrics() {
  local node="$1" dir="$2" expected="$3" job="vzdump-$1"
  local expected_count completed_count latest_ts state
  expected_count="$(echo "$expected" | tr ',' '\n' | grep -cE '^[0-9]+$' || true)"
  metric homelab_backup_expected_guests "job=\"$job\"" "$expected_count"

  if [ "$NAS_OK" -eq 0 ]; then
    report "$job" unknown 0 0
    return
  fi
  if [ ! -d "$dir" ]; then
    metric homelab_backup_completed_guests "job=\"$job\"" 0
    report "$job" stale 0 0
    return
  fi

  # Newest archive for this node, and the VMIDs with an archive in the window.
  latest_ts="$(find "$dir" -maxdepth 1 -type f \( -name '*.tar.zst' -o -name '*.vma.zst' \) -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1 || true)"
  latest_ts="${latest_ts:-0}"
  local completed_vmid_list
  completed_vmid_list="$(find "$dir" -maxdepth 1 -type f \( -name '*.tar.zst' -o -name '*.vma.zst' \) -mmin -$((THRESHOLD_DAILY / 60)) -printf '%f\n' 2>/dev/null \
    | grep -oE 'vzdump-(lxc|qemu)-[0-9]+' | sed -E 's/vzdump-(lxc|qemu)-//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
  completed_count="$(comm -12 \
      <(echo "$expected" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -u) \
      <(echo "$completed_vmid_list" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -u) | wc -l)"
  metric homelab_backup_completed_guests "job=\"$job\"" "$completed_count"

  if ! fresh "$latest_ts"; then
    state=stale
  elif [ "$completed_count" -eq "$expected_count" ]; then
    state=ok
  else
    state=failed   # ran recently but missed expected guests
  fi
  report "$job" "$state" "$latest_ts" "$latest_ts"
}

# Helper: freshness of a file or directory tree. A `.last-success` stamp
# (written by jobs that rsync with -a and so keep source mtimes) wins over
# file times; otherwise the newest file under the path counts.
# Args: job_name path
file_freshness_metrics() {
  local job="$1" path="$2" ts
  if [ "$NAS_OK" -eq 0 ]; then
    report "$job" unknown 0 0
    return
  fi
  if [ -f "$path/.last-success" ]; then
    ts="$(tr -dc '0-9' < "$path/.last-success")"
  elif [ -e "$path" ]; then
    ts="$(find "$path" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1 || true)"
  fi
  ts="${ts:-0}"
  if fresh "$ts"; then report "$job" ok "$ts" "$ts"; else report "$job" stale "$ts" "$ts"; fi
}

# ── Header ───────────────────────────────────────────────────────────────────
cat > "$TMP_FILE" <<EOF
# HELP homelab_backup_last_success_seconds Unix timestamp of the last successful backup.
# TYPE homelab_backup_last_success_seconds gauge
# HELP homelab_backup_last_attempt_seconds Unix timestamp of the last backup attempt.
# TYPE homelab_backup_last_attempt_seconds gauge
# HELP homelab_backup_success 1 if the last attempt succeeded, 0 otherwise.
# TYPE homelab_backup_success gauge
# HELP homelab_backup_state 1 for the job's current state (ok, failed, stale, unknown).
# TYPE homelab_backup_state gauge
# HELP homelab_backup_expected_targets Number of expected backup targets.
# TYPE homelab_backup_expected_targets gauge
# HELP homelab_backup_completed_targets Number of completed backup targets.
# TYPE homelab_backup_completed_targets gauge
# HELP homelab_backup_expected_guests Number of expected Proxmox guests.
# TYPE homelab_backup_expected_guests gauge
# HELP homelab_backup_completed_guests Number of completed Proxmox guests.
# TYPE homelab_backup_completed_guests gauge
# HELP homelab_backup_storage_free_bytes Free space on backup storage.
# TYPE homelab_backup_storage_free_bytes gauge
# HELP homelab_backup_storage_total_bytes Total space on backup storage.
# TYPE homelab_backup_storage_total_bytes gauge
# HELP homelab_restore_test_last_success_seconds Unix timestamp of the last passed restore drill (0: none). A drill restores ONE sampled target in isolation.
# TYPE homelab_restore_test_last_success_seconds gauge
# HELP homelab_restore_test_last_attempt_seconds Unix timestamp of the last restore drill.
# TYPE homelab_restore_test_last_attempt_seconds gauge
# HELP homelab_restore_test_success 1 if the last restore drill passed.
# TYPE homelab_restore_test_success gauge
# HELP homelab_restore_test_sampled_targets Targets the last drill restored (of homelab_restore_test_eligible_targets).
# TYPE homelab_restore_test_sampled_targets gauge
# HELP homelab_restore_test_eligible_targets Targets with a copy in the recovery point the last drill used.
# TYPE homelab_restore_test_eligible_targets gauge
# HELP homelab_backup_collector_last_run_seconds Unix timestamp of the last collector run.
# TYPE homelab_backup_collector_last_run_seconds gauge
# HELP homelab_backup_collector_success 1 if the collector could read the backup evidence.
# TYPE homelab_backup_collector_success gauge
EOF

# ── App-data backup ──────────────────────────────────────────────────────────
APP_STATUS="$NAS_ROOT/backups/homelab/backup-status.json"
app_expected=0 app_completed=0
if [ "$NAS_OK" -eq 0 ]; then
  report app-data unknown 0 0
elif [ ! -e "$APP_STATUS" ]; then
  report app-data stale 0 0
elif read -r app_last_attempt app_last_success app_success app_expected app_completed \
     < <(python3 - "$APP_STATUS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(int(d["last_attempt"]), int(d.get("last_success") or 0), int(bool(d["success"])),
      int(d.get("expected_targets", 0)), int(d.get("completed_targets", 0)))
PY
     ); then
  # The runner's own verdict on its latest attempt; staleness on top.
  if ! fresh "$app_last_attempt"; then state=stale
  elif [ "$app_success" -eq 1 ]; then state=ok
  else state=failed
  fi
  report app-data "$state" "$app_last_success" "$app_last_attempt"
else
  echo "WARN: cannot parse $APP_STATUS" >&2
  report app-data unknown 0 0
fi
metric homelab_backup_expected_targets "job=\"app-data\"" "$app_expected"
metric homelab_backup_completed_targets "job=\"app-data\"" "$app_completed"

# ── Proxmox vzdump ───────────────────────────────────────────────────────────
# Expected VMIDs per node are derived from inventory/hosts.yml, without retired
# guests (vzdump: false).
mapfile -t VZDUMP_NODES < <(python3 - "$INVENTORY" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    inv = yaml.safe_load(f)
for node in inv.get('proxmox_cluster', {}).get('nodes', []):
    ids = []
    for kind in ('lxc', 'vm'):
        for g in inv.get('guests', {}).get(kind, []):
            if g.get('node') == node and g.get('vzdump', True) is not False:
                ids.append(str(g['id']))
    print(f"{node}|{','.join(ids)}")
PY
)

for entry in "${VZDUMP_NODES[@]}"; do
  node="${entry%%|*}"
  vmids="${entry#*|}"
  vzdump_metrics "$node" "$NAS_ROOT/backups/hosts/proxmox/$node/dump" "$vmids"
done

# ── Host / service configuration backups ─────────────────────────────────────
# burndev-config: scripts/backup-burndev-config.sh (root cron on burndev).
# kwsdisplay-config / grafana-db: the app-data runner's kwsdisplay-config
# target (inventory/hosts.yml); grafana.db is an SQLite-API snapshot, so its own
# mtime is the snapshot time.
APP_NATIVE="$NAS_ROOT/backups/homelab/current/native"
file_freshness_metrics "burndev-config" "$NAS_ROOT/backups/hosts/burndev"
file_freshness_metrics "kwsdisplay-config" "$APP_NATIVE/kwsdisplay-config"
file_freshness_metrics "grafana-db" "$APP_NATIVE/kwsdisplay-config/sqlite_home_npburney_.local_share_docker_volumes_monitoring_grafana-data__data_grafana.db/grafana.db"

# Home Assistant backups live under the HA config tree on the NAS if they are
# mirrored; otherwise look for .tar snapshots in common HAOS backup locations.
HA_BACKUP_PATH="${HA_BACKUP_PATH:-$NAS_ROOT/backups/services/homeassistant}"
file_freshness_metrics "homeassistant" "$HA_BACKUP_PATH"

# ── Restore drill (sampled, isolated; restore-app-data.sh drill) ─────────────
# Not reported when the share is missing; reported as 0 when no drill ran yet.
DRILL_STATUS="$NAS_ROOT/backups/homelab/restore-drill.json"
if [ "$NAS_OK" -eq 1 ]; then
  drill="0 0 0 0 0"
  if [ -e "$DRILL_STATUS" ]; then
    drill="$(python3 - "$DRILL_STATUS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(int(d.get("last_success") or 0), int(d["last_attempt"]), int(bool(d["success"])),
      int(d.get("sampled_targets", 0)), int(d.get("eligible_targets", 0)))
PY
)" || { echo "WARN: cannot parse $DRILL_STATUS" >&2; drill=""; }
  fi
  if [ -n "$drill" ]; then
    read -r d_ok d_try d_succ d_samp d_elig <<< "$drill"
    metric homelab_restore_test_last_success_seconds "" "$d_ok"
    metric homelab_restore_test_last_attempt_seconds "" "$d_try"
    metric homelab_restore_test_success "" "$d_succ"
    metric homelab_restore_test_sampled_targets "" "$d_samp"
    metric homelab_restore_test_eligible_targets "" "$d_elig"
  fi
fi

# ── NAS backup storage capacity ──────────────────────────────────────────────
# Not reported when the share is missing (0/0 would read as "full").
if [ "$NAS_OK" -eq 1 ]; then
  read -r total used avail <<< "$(df -B1 --output=size,used,avail "$NAS_ROOT/backups" | tail -1)"
  metric homelab_backup_storage_total_bytes "path=\"$NAS_ROOT/backups\"" "$total"
  metric homelab_backup_storage_free_bytes "path=\"$NAS_ROOT/backups\"" "$avail"
fi

# ── Collector self-metrics ───────────────────────────────────────────────────
# success 0 = ran, but could not read the backup evidence (jobs are unknown).
metric homelab_backup_collector_last_run_seconds "" "$NOW_EPOCH"
metric homelab_backup_collector_success "" "$NAS_OK"

# Publish atomically: rename within the directory, readable by node-exporter.
chmod 644 "$TMP_FILE"
mv -f "$TMP_FILE" "$PROM_FILE"
trap - EXIT
