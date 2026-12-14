#!/usr/bin/env bash
# Compare the live Servarr configuration against the repository and secrets.
# Exit 0 if no drift, exit 1 if differences are found.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${HOME}/.secrets/docker-servarr.env"
LIVE_DIR="/opt/docker/servarr"
REPO_COMPOSE="$REPO_DIR/iac/docker/burndev/servarr/compose.yaml"
LIVE_COMPOSE="$LIVE_DIR/docker-compose.yaml"
LIVE_ENV="$LIVE_DIR/.env"

DRIFT=0

# Compare compose files.
if [ ! -f "$LIVE_COMPOSE" ]; then
  echo "DRIFT: live compose file missing: $LIVE_COMPOSE"
  DRIFT=1
elif ! diff -q "$REPO_COMPOSE" "$LIVE_COMPOSE" >/dev/null 2>&1; then
  echo "DRIFT: compose file differs from repository"
  diff -u "$REPO_COMPOSE" "$LIVE_COMPOSE" || true
  DRIFT=1
else
  echo "OK: compose file matches repository"
fi

# Compare .env against secrets.
if [ ! -f "$LIVE_ENV" ]; then
  echo "DRIFT: live .env missing: $LIVE_ENV"
  DRIFT=1
elif ! diff -q "$SECRET" "$LIVE_ENV" >/dev/null 2>&1; then
  echo "DRIFT: live .env differs from $SECRET"
  DRIFT=1
else
  echo "OK: .env matches secrets file"
fi

if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for Servarr."
else
  echo "Drift detected. Run: bash scripts/deploy-servarr.sh"
  exit 1
fi
