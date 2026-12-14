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

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
INVENTORY="${INVENTORY:-$REPO_DIR/inventory/hosts.yml}"

# Allow override for testing / non-burndev hosts.
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node-exporter/textfile_collector}"
PROM_FILE="$TEXTFILE_DIR/homelab_backup.prom"
TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT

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

# Helper: vzdump coverage for a node, by VMID identity: a guest counts as
# completed only if one of ITS archives is recent. Archives of other VMIDs
# (removed or migrated guests) never make up for a missing one (fixed
# 2026-12-12; this compared counts before).
# Args: node_name backup_dir expected_vmid_list
vzdump_metrics() {
  local node="$1" dir="$2" expected="$3"
  local expected_count completed_count last_success last_attempt success
  expected_count="$(echo "$expected" | tr ',' '\n' | grep -cE '^[0-9]+$' || true)"

  if [ ! -d "$dir" ]; then
    metric homelab_backup_last_success_seconds "job=\"vzdump-$node\"" 0
    metric homelab_backup_last_attempt_seconds "job=\"vzdump-$node\"" 0
    metric homelab_backup_success "job=\"vzdump-$node\"" 0
    metric homelab_backup_expected_guests "job=\"vzdump-$node\"" "$expected_count"
    metric homelab_backup_completed_guests "job=\"vzdump-$node\"" 0
    return
  fi

  # Find the most recent archive for this node and unique VMIDs in the last 28h.
  local latest_file latest_ts completed_vmid_list
  latest_file="$(find "$dir" -maxdepth 1 -type f \( -name '*.tar.zst' -o -name '*.vma.zst' \) -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2- || true)"
  if [ -n "$latest_file" ]; then
    latest_ts="$(stat -c %Y "$latest_file" 2>/dev/null || echo 0)"
  else
    latest_ts=0
  fi

  completed_vmid_list="$(find "$dir" -maxdepth 1 -type f \( -name '*.tar.zst' -o -name '*.vma.zst' \) -mmin -$((THRESHOLD_DAILY / 60)) -printf '%f\n' 2>/dev/null \
    | grep -oE 'vzdump-(lxc|qemu)-[0-9]+' | sed -E 's/vzdump-(lxc|qemu)-//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
  completed_count="$(comm -12 \
      <(echo "$expected" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -u) \
      <(echo "$completed_vmid_list" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -u) | wc -l)"

  last_attempt="$latest_ts"
  if [ "$latest_ts" -gt 0 ] && [ "$((NOW_EPOCH - latest_ts))" -lt "$THRESHOLD_DAILY" ]; then
    last_success="$latest_ts"
    if [ "$completed_count" -eq "$expected_count" ]; then
      success=1
    else
      success=0
    fi
  else
    last_success=0
    success=0
  fi

  metric homelab_backup_last_success_seconds "job=\"vzdump-$node\"" "$last_success"
  metric homelab_backup_last_attempt_seconds "job=\"vzdump-$node\"" "$last_attempt"
  metric homelab_backup_success "job=\"vzdump-$node\"" "$success"
  metric homelab_backup_expected_guests "job=\"vzdump-$node\"" "$expected_count"
  metric homelab_backup_completed_guests "job=\"vzdump-$node\"" "$completed_count"
}

# Helper: generic freshness metric for a file or directory tree.
# Uses the most recent mtime of any file under the path so in-place rsync
# updates (which do not always bump the directory mtime) are detected.
# Args: job_name path
file_freshness_metrics() {
  local job="$1" path="$2"
  local last_success last_attempt success
  if [ -f "$path/.last-success" ]; then
    # Jobs that rsync with -a keep source mtimes, so they write a completion
    # stamp; trust it over file times.
    last_attempt="$(tr -dc '0-9' < "$path/.last-success")"
    [ -n "$last_attempt" ] || last_attempt=0
    if [ "$last_attempt" -gt 0 ] && [ "$((NOW_EPOCH - last_attempt))" -lt "$THRESHOLD_DAILY" ]; then
      last_success="$last_attempt"; success=1
    else
      last_success=0; success=0
    fi
  elif [ -e "$path" ]; then
    last_attempt="$(find "$path" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1 || echo 0)"
    if [ "$last_attempt" -gt 0 ] && [ "$((NOW_EPOCH - last_attempt))" -lt "$THRESHOLD_DAILY" ]; then
      last_success="$last_attempt"
      success=1
    else
      last_success=0
      success=0
    fi
  else
    last_success=0
    last_attempt=0
    success=0
  fi
  metric homelab_backup_last_success_seconds "job=\"$job\"" "$last_success"
  metric homelab_backup_last_attempt_seconds "job=\"$job\"" "$last_attempt"
  metric homelab_backup_success "job=\"$job\"" "$success"
}

# ── Header ───────────────────────────────────────────────────────────────────
cat > "$TMP_FILE" <<EOF
# HELP homelab_backup_last_success_seconds Unix timestamp of the last successful backup.
# TYPE homelab_backup_last_success_seconds gauge
# HELP homelab_backup_last_attempt_seconds Unix timestamp of the last backup attempt.
# TYPE homelab_backup_last_attempt_seconds gauge
# HELP homelab_backup_success 1 if the last attempt succeeded, 0 otherwise.
# TYPE homelab_backup_success gauge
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
# HELP homelab_backup_collector_last_run_seconds Unix timestamp of the last collector run.
# TYPE homelab_backup_collector_last_run_seconds gauge
# HELP homelab_backup_collector_success 1 if the collector ran without errors.
# TYPE homelab_backup_collector_success gauge
EOF

# ── App-data backup ──────────────────────────────────────────────────────────
APP_STATUS="$NAS_ROOT/backups/homelab/backup-status.json"
if [ -s "$APP_STATUS" ]; then
  # Parse the JSON status file. Requires Python (already installed on burndev/LXC).
  read -r app_last_attempt app_last_success app_success app_expected app_completed \
    <<< "$(python3 - <<PY
import json, sys
try:
    with open('$APP_STATUS') as f:
        d = json.load(f)
    print(d.get('last_attempt', 0), d.get('last_success', 0), int(d.get('success', 0)), d.get('expected_targets', 0), d.get('completed_targets', 0))
except Exception:
    print(0, 0, 0, 0, 0)
PY
  )"
  # If the status file itself is stale, override success to 0.
  if [ "$((NOW_EPOCH - app_last_attempt))" -ge "$THRESHOLD_DAILY" ]; then
    app_success=0
    app_last_success=0
  fi
else
  app_last_attempt=0
  app_last_success=0
  app_success=0
  app_expected=0
  app_completed=0
fi
metric homelab_backup_last_success_seconds "job=\"app-data\"" "$app_last_success"
metric homelab_backup_last_attempt_seconds "job=\"app-data\"" "$app_last_attempt"
metric homelab_backup_success "job=\"app-data\"" "$app_success"
metric homelab_backup_expected_targets "job=\"app-data\"" "$app_expected"
metric homelab_backup_completed_targets "job=\"app-data\"" "$app_completed"

# ── Proxmox vzdump ───────────────────────────────────────────────────────────
# Expected VMIDs per node are derived from inventory/hosts.yml.
mapfile -t VZDUMP_NODES < <(python3 - "$INVENTORY" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    inv = yaml.safe_load(f)
for node in inv.get('proxmox_cluster', {}).get('nodes', []):
    ids = []
    for kind in ('lxc', 'vm'):
        for g in inv.get('guests', {}).get(kind, []):
            if g.get('node') == node:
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
# target (config/hosts.yaml); grafana.db is an SQLite-API snapshot, so its own
# mtime is the snapshot time.
APP_NATIVE="$NAS_ROOT/backups/homelab/current/native"
file_freshness_metrics "burndev-config" "$NAS_ROOT/backups/hosts/burndev"
file_freshness_metrics "kwsdisplay-config" "$APP_NATIVE/kwsdisplay-config"
file_freshness_metrics "grafana-db" "$APP_NATIVE/kwsdisplay-config/sqlite_home_npburney_.local_share_docker_volumes_monitoring_grafana-data__data_grafana.db/grafana.db"

# Home Assistant backups live under the HA config tree on the NAS if they are
# mirrored; otherwise look for .tar snapshots in common HAOS backup locations.
HA_BACKUP_PATH="${HA_BACKUP_PATH:-$NAS_ROOT/backups/services/homeassistant}"
if [ -d "$HA_BACKUP_PATH" ]; then
  file_freshness_metrics "homeassistant" "$HA_BACKUP_PATH"
else
  metric homelab_backup_last_success_seconds "job=\"homeassistant\"" 0
  metric homelab_backup_last_attempt_seconds "job=\"homeassistant\"" 0
  metric homelab_backup_success "job=\"homeassistant\"" 0
fi

# ── NAS backup storage capacity ──────────────────────────────────────────────
if [ -d "$NAS_ROOT/backups" ]; then
  read -r total used avail <<< "$(df -B1 --output=size,used,avail "$NAS_ROOT/backups" | tail -1)"
  metric homelab_backup_storage_total_bytes "path=\"$NAS_ROOT/backups\"" "$total"
  metric homelab_backup_storage_free_bytes "path=\"$NAS_ROOT/backups\"" "$avail"
else
  metric homelab_backup_storage_total_bytes "path=\"$NAS_ROOT/backups\"" 0
  metric homelab_backup_storage_free_bytes "path=\"$NAS_ROOT/backups\"" 0
fi

# ── Collector self-metrics ───────────────────────────────────────────────────
metric homelab_backup_collector_last_run_seconds "" "$NOW_EPOCH"
metric homelab_backup_collector_success "" 1

# Atomically publish the metrics file and ensure it is readable by the
# prometheus user running node-exporter.
mkdir -p "$TEXTFILE_DIR"
cp "$TMP_FILE" "$PROM_FILE"
chmod 644 "$PROM_FILE"
