#!/usr/bin/env bash
# Write a synthetic stale backup metrics file to the node-exporter textfile
# collector directory. This is used ONLY for end-to-end alert testing; it does
# not touch any real backup data.
#
# Usage (as root):
#   TEXTFILE_DIR=/var/lib/node-exporter/textfile_collector bash tests/manual/backup-metrics-stale.sh
#
# Manual tool, not shipped to /opt/homelab: it replaces the real metrics file
# until backup-metrics.sh next runs (burndev root cron, every 5 minutes), so
# alerts fire or clear for real. Use it to test notification delivery end to
# end once a contact point is chosen. The job list is written out here and
# must match backup-metrics.sh and the backup-missing alert rule. As root,
# from a checkout you have read: run it, watch the alert, then run
# scripts/backup-metrics.sh (or wait 5 minutes).
#
# The file it writes will make Grafana alert rules fire for:
#   - app-data backup stale/failed
#   - vzdump-pve-core stale/incomplete
#   - burndev-config stale
#
# Run scripts/backup-metrics.sh afterwards to restore real metrics.

TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node-exporter/textfile_collector}"
PROM_FILE="$TEXTFILE_DIR/homelab_backup.prom"
NOW="$(date +%s)"
STALE="$((NOW - 48 * 3600))"   # 48 hours ago
HOSTNAME="$(hostname -s)"

mkdir -p "$TEXTFILE_DIR"
cat > "$PROM_FILE" <<EOF
# HELP homelab_backup_last_success_seconds Unix timestamp of the last successful backup.
# TYPE homelab_backup_last_success_seconds gauge
homelab_backup_last_success_seconds{host="$HOSTNAME",job="app-data"} $STALE
homelab_backup_last_success_seconds{host="$HOSTNAME",job="vzdump-pve-core"} $STALE
homelab_backup_last_success_seconds{host="$HOSTNAME",job="vzdump-pve-exu"} $STALE
homelab_backup_last_success_seconds{host="$HOSTNAME",job="vzdump-pve-gpu"} $STALE
homelab_backup_last_success_seconds{host="$HOSTNAME",job="burndev-config"} $STALE
homelab_backup_last_success_seconds{host="$HOSTNAME",job="kwsdisplay-config"} 0
homelab_backup_last_success_seconds{host="$HOSTNAME",job="grafana-db"} $NOW
homelab_backup_last_success_seconds{host="$HOSTNAME",job="homeassistant"} $NOW
# HELP homelab_backup_last_attempt_seconds Unix timestamp of the last backup attempt.
# TYPE homelab_backup_last_attempt_seconds gauge
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="app-data"} $STALE
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="vzdump-pve-core"} $STALE
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="vzdump-pve-exu"} $STALE
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="vzdump-pve-gpu"} $STALE
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="burndev-config"} $STALE
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="kwsdisplay-config"} 0
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="grafana-db"} $NOW
homelab_backup_last_attempt_seconds{host="$HOSTNAME",job="homeassistant"} $NOW
# HELP homelab_backup_success 1 if the last attempt succeeded, 0 otherwise.
# TYPE homelab_backup_success gauge
homelab_backup_success{host="$HOSTNAME",job="app-data"} 0
homelab_backup_success{host="$HOSTNAME",job="vzdump-pve-core"} 0
homelab_backup_success{host="$HOSTNAME",job="vzdump-pve-exu"} 0
homelab_backup_success{host="$HOSTNAME",job="vzdump-pve-gpu"} 0
homelab_backup_success{host="$HOSTNAME",job="burndev-config"} 0
homelab_backup_success{host="$HOSTNAME",job="kwsdisplay-config"} 0
homelab_backup_success{host="$HOSTNAME",job="grafana-db"} 1
homelab_backup_success{host="$HOSTNAME",job="homeassistant"} 1
# HELP homelab_backup_expected_targets Number of expected backup targets.
# TYPE homelab_backup_expected_targets gauge
homelab_backup_expected_targets{host="$HOSTNAME",job="app-data"} 16
homelab_backup_completed_targets{host="$HOSTNAME",job="app-data"} 16
# HELP homelab_backup_expected_guests Number of expected Proxmox guests.
# TYPE homelab_backup_expected_guests gauge
homelab_backup_expected_guests{host="$HOSTNAME",job="vzdump-pve-core"} 7
homelab_backup_completed_guests{host="$HOSTNAME",job="vzdump-pve-core"} 1
homelab_backup_expected_guests{host="$HOSTNAME",job="vzdump-pve-exu"} 7
homelab_backup_completed_guests{host="$HOSTNAME",job="vzdump-pve-exu"} 0
homelab_backup_expected_guests{host="$HOSTNAME",job="vzdump-pve-gpu"} 3
homelab_backup_completed_guests{host="$HOSTNAME",job="vzdump-pve-gpu"} 0
# HELP homelab_backup_storage_free_bytes Free space on backup storage.
# TYPE homelab_backup_storage_free_bytes gauge
homelab_backup_storage_total_bytes{host="$HOSTNAME",path="/mnt/syn/backups"} 57569741635584
homelab_backup_storage_free_bytes{host="$HOSTNAME",path="/mnt/syn/backups"} 43784671330304
# HELP homelab_backup_collector_last_run_seconds Unix timestamp of the last collector run.
# TYPE homelab_backup_collector_last_run_seconds gauge
homelab_backup_collector_last_run_seconds{host="$HOSTNAME"} $NOW
# HELP homelab_backup_collector_success 1 if the collector ran without errors.
# TYPE homelab_backup_collector_success gauge
homelab_backup_collector_success{host="$HOSTNAME"} 1
# HELP homelab_backup_state 1 for the job's current state (ok, failed, stale, unknown).
# TYPE homelab_backup_state gauge
homelab_backup_state{host="$HOSTNAME",job="app-data",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="app-data",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="app-data",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="app-data",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-core",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-core",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-core",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-core",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-exu",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-exu",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-exu",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-exu",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-gpu",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-gpu",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-gpu",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="vzdump-pve-gpu",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="burndev-config",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="burndev-config",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="burndev-config",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="burndev-config",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="kwsdisplay-config",state="ok"} 0
homelab_backup_state{host="$HOSTNAME",job="kwsdisplay-config",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="kwsdisplay-config",state="stale"} 1
homelab_backup_state{host="$HOSTNAME",job="kwsdisplay-config",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="grafana-db",state="ok"} 1
homelab_backup_state{host="$HOSTNAME",job="grafana-db",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="grafana-db",state="stale"} 0
homelab_backup_state{host="$HOSTNAME",job="grafana-db",state="unknown"} 0
homelab_backup_state{host="$HOSTNAME",job="homeassistant",state="ok"} 1
homelab_backup_state{host="$HOSTNAME",job="homeassistant",state="failed"} 0
homelab_backup_state{host="$HOSTNAME",job="homeassistant",state="stale"} 0
homelab_backup_state{host="$HOSTNAME",job="homeassistant",state="unknown"} 0
EOF
chmod 644 "$PROM_FILE"
echo "Wrote synthetic stale metrics to $PROM_FILE"
