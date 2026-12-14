#!/usr/bin/env bash
# Nightly detection: run every drift and freshness check, and export one
# Prometheus metric per check for node-exporter's textfile collector on
# burndev. Changes nothing anywhere (all checks are read-only).
#
#   homelab_check_success{check="..."}        1 ok, 0 failed
#   homelab_check_duration_seconds{check="..."}
#   homelab_containers_unhealthy{host="..."}  unhealthy containers per Docker host
#   homelab_health_last_run_timestamp
#
# Runs from npburney's crontab on burndev (iac/backup/burndev-user.cron).
# The metrics file must exist and be writable by npburney (created once as
# root, see docs/runbook.md). Logs per check go to $STATE/health/<check>.log.
#
# Usage: bash scripts/homelab-health-check.sh [check ...]   (default: all)
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1
STATE="${STATE:-$HOME/.local/state/homelab}"
PROM_FILE="${PROM_FILE:-/var/lib/node-exporter/textfile_collector/homelab_health.prom}"
# Home Assistant writes its own daily automatic backups to this NAS share
# (HA backup location "synology", CIFS). This only checks they are fresh.
HA_BACKUP_DIR="${HA_BACKUP_DIR:-/mnt/syn/backups/services/homeassistant}"
HA_MAX_AGE_H="${HA_MAX_AGE_H:-36}"
LOGDIR="$STATE/health"
mkdir -p "$LOGDIR"
export ANSIBLE_NOCOLOR=1 HOMELAB_INVENTORY_LIVE=1

ALL=(stacks caddy k8s backup-runner backup-freshness ha-backup inventory validate)
CHECKS=("${@:-${ALL[@]}}")
metrics=()

check_stacks() {
  (cd iac/ansible && .venv/bin/ansible-playbook playbooks/deploy-stacks.yml \
      --check --diff -e stacks_serial=100%) > "$LOGDIR/stacks.out" 2>&1 || return 1
  # Any "changed" in check mode means live differs from the repo.
  ! grep -qE 'changed=[1-9]' "$LOGDIR/stacks.out"
}
check_caddy()            { bash scripts/check-caddy-drift.sh; }
check_k8s()              { bash scripts/check-k8s-drift.sh; }
check_backup-runner()    { bash scripts/check-backup-runner-drift.sh; }
check_backup-freshness() { python3 scripts/check-backup-freshness.py; }
check_validate()         { make -s validate; }
check_ha-backup() {
  local newest
  newest=$(find "$HA_BACKUP_DIR" -maxdepth 1 -name '*.tar' -mmin "-$((HA_MAX_AGE_H * 60))" | head -1)
  [ -n "$newest" ] || { echo "no Home Assistant backup newer than ${HA_MAX_AGE_H}h in $HA_BACKUP_DIR"; return 1; }
  echo "newest: $newest"
}
check_inventory() {
  bash scripts/audit/collect.sh "$STATE/audit/raw" >/dev/null 2>&1
  python3 scripts/audit/compare.py "$STATE/audit/raw" > "$STATE/audit/drift.md"
}

unhealthy_containers() {
  (cd iac/ansible && timeout 600 .venv/bin/ansible stack_hosts -o -m ansible.builtin.shell \
      -a 'docker ps -q --filter health=unhealthy | wc -l') 2>/dev/null \
    | sed -nE 's/^([^ |]+) \| CHANGED.*\(stdout\) *([0-9]+).*/\1 \2/p'
}

for c in "${CHECKS[@]}"; do
  start=$(date +%s)
  if "check_$c" > "$LOGDIR/$c.log" 2>&1; then ok=1; else ok=0; fi
  dur=$(( $(date +%s) - start ))
  echo "$(date -Is) $c ok=$ok ${dur}s"
  metrics+=("homelab_check_success{check=\"$c\"} $ok" "homelab_check_duration_seconds{check=\"$c\"} $dur")
done

while read -r host n; do
  metrics+=("homelab_containers_unhealthy{host=\"$host\"} $n")
done < <(unhealthy_containers)

{
  echo "# HELP homelab_check_success Nightly homelab check result (1 ok, 0 failed)."
  echo "# TYPE homelab_check_success gauge"
  echo "# HELP homelab_containers_unhealthy Containers reporting unhealthy, per Docker host."
  echo "# TYPE homelab_containers_unhealthy gauge"
  printf '%s\n' "${metrics[@]}"
  echo "homelab_health_last_run_timestamp $(date +%s)"
} > "$STATE/homelab_health.prom.tmp"
# The textfile directory is root-owned; the file itself is ours. Overwrite in
# place (cat) since we cannot rename into the directory.
if [ -w "$PROM_FILE" ]; then
  cat "$STATE/homelab_health.prom.tmp" > "$PROM_FILE"
else
  echo "WARN: $PROM_FILE not writable; metrics left in $STATE/homelab_health.prom.tmp" >&2
fi
