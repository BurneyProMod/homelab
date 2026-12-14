#!/usr/bin/env bash
# Compare the live Servarr configuration against the repository and secrets.
# Exit 0 if no drift, 1 if differences are found, 2 if it could not compare
# (secrets file or a live file unreadable): the result then says nothing
# about drift. Legacy wrapper: `make stacks-check` covers the same stack.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${HOME}/.secrets/docker-servarr.env"
LIVE_DIR="${SERVARR_LIVE_DIR:-/opt/docker/servarr}"  # tests point it at a sandbox
REPO_COMPOSE="$REPO_DIR/iac/docker/burndev/servarr/compose.yaml"
LIVE_COMPOSE="$LIVE_DIR/docker-compose.yaml"
LIVE_ENV="$LIVE_DIR/.env"

DRIFT=0

[ -r "$SECRET" ] || { echo "ERROR: cannot read $SECRET (exit 2, drift unknown)"; exit 2; }

# same: 0 same, 1 differ, 2 could not compare (exit 2 from the script).
same() {
  local rc=0
  diff -q "$1" "$2" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || { echo "ERROR: cannot compare $1 and $2 (exit 2, drift unknown)"; exit 2; }
  return "$rc"
}

# Compare compose files.
if [ ! -f "$LIVE_COMPOSE" ]; then
  echo "DRIFT: live compose file missing: $LIVE_COMPOSE"
  DRIFT=1
elif ! same "$REPO_COMPOSE" "$LIVE_COMPOSE"; then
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
elif ! same "$SECRET" "$LIVE_ENV"; then
  echo "DRIFT: live .env differs from $SECRET"
  DRIFT=1
else
  echo "OK: .env matches secrets file"
fi

if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for Servarr."
else
  echo "Drift detected. Run: make deploy-stacks HOST=burndev STACK=servarr"
  exit 1
fi
