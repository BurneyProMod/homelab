#!/usr/bin/env bash
# Nightly configuration backup of burndev itself (runs as root on burndev).
#
# The app-data runner on LXC 115 connects to burndev as npburney, which cannot
# read most of /etc, so host configuration is copied locally by root instead.
# Media/app data under /opt/docker is covered by the runner's burndev-media
# target; only compose/config files are taken from /opt/docker here.
#
# Layout under $NAS_ROOT/backups/hosts/burndev/:
#   etc/            full /etc
#   crontabs/       /var/spool/cron/crontabs
#   opt-docker/     compose files, .env and *.conf/*.yml/*.toml/*.ini under /opt/docker
#   secrets/        encrypted copies of the secrets (scripts/backup-secrets.sh)
#   .last-success   epoch of the last clean run (read by backup-metrics.sh)
#
# Install: see iac/backup/burndev-config.cron
set -euo pipefail

NAS_ROOT="${NAS_ROOT:-/mnt/syn}"
DEST="$NAS_ROOT/backups/hosts/burndev"
LOG_FILE="/var/log/backup-burndev-config.log"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

if ! mountpoint -q "$NAS_ROOT"; then
  log "ERROR: NAS not mounted at $NAS_ROOT. Aborting."
  exit 1
fi

failures=0
copy() { # src dest [rsync args...]
  local src="$1" dest="$2"; shift 2
  mkdir -p "$dest"
  if ! rsync -aHAX --delete "$@" "$src/" "$dest/" 2>>"$LOG_FILE"; then
    log "  WARN: rsync failed for $src"
    failures=$((failures + 1))
  fi
}

log "== burndev config backup =="
copy /etc "$DEST/etc"
copy /var/spool/cron/crontabs "$DEST/crontabs"
copy /opt/docker "$DEST/opt-docker" \
  --prune-empty-dirs \
  --include='*/' \
  --include='compose.y*ml' --include='docker-compose*.y*ml' --include='.env' \
  --include='*.conf' --include='*.yml' --include='*.yaml' --include='*.toml' --include='*.ini' \
  --exclude='*'

# ~/.secrets and the repo's untracked secrets, encrypted (nothing else here
# covers them).
if ! bash "$(dirname "${BASH_SOURCE[0]}")/backup-secrets.sh" "$DEST/secrets" >> "$LOG_FILE" 2>&1; then
  log "  WARN: secrets backup failed (see $LOG_FILE)"
  failures=$((failures + 1))
fi

if [ "$failures" -gt 0 ]; then
  log "burndev config backup FINISHED WITH $failures FAILURES"
  exit 1
fi
date +%s > "$DEST/.last-success.tmp" && mv -f "$DEST/.last-success.tmp" "$DEST/.last-success"
log "burndev config backup complete ($(du -sh "$DEST/etc" "$DEST/crontabs" "$DEST/opt-docker" 2>/dev/null | awk '{s=s" "$2"="$1} END{print s}'))"
