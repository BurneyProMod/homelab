#!/usr/bin/env bash
# Deploy the Servarr Docker Compose stack from the repository to the live
# location on burndev. This script does NOT restart running containers unless
# the --restart flag is passed; it only stages configuration and validates it.
#
# Usage:
#   bash scripts/deploy-servarr.sh          # stage config, validate, do not restart
#   bash scripts/deploy-servarr.sh --restart  # stage config, validate, restart if changed

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${HOME}/.secrets/docker-servarr.env"
DEST_DIR="/opt/docker/servarr"
COMPOSE_SRC="$REPO_DIR/iac/docker/burndev/servarr/compose.yaml"
COMPOSE_DEST="$DEST_DIR/docker-compose.yaml"
RESTART=false

[ "${1:-}" = "--restart" ] && RESTART=true

if [ ! -f "$SECRET" ]; then
  echo "ERROR: secrets file not found: $SECRET"
  echo "Create it from iac/docker/burndev/servarr/.env.example or copy the live .env."
  exit 1
fi

if [ ! -f "$COMPOSE_SRC" ]; then
  echo "ERROR: compose file not found in repo: $COMPOSE_SRC"
  exit 1
fi

# Ensure destination directory exists.
mkdir -p "$DEST_DIR"

# Stage the compose file from the repository (authoritative source).
install -m 644 "$COMPOSE_SRC" "$COMPOSE_DEST"

# Stage the environment file from secrets.
install -m 600 "$SECRET" "$DEST_DIR/.env"

# Validate the staged configuration.
if ! docker compose -f "$COMPOSE_DEST" config -q >/dev/null 2>&1; then
  echo "ERROR: docker compose validation failed for $COMPOSE_DEST"
  docker compose -f "$COMPOSE_DEST" config
  exit 1
fi

echo "Servarr configuration staged at $DEST_DIR"

if $RESTART; then
  echo "Restarting Servarr stack..."
  docker compose -f "$COMPOSE_DEST" up -d
  echo "Servarr stack restarted."
else
  echo "No restart requested. To apply changes, run:"
  echo "  docker compose -f $COMPOSE_DEST up -d"
fi
