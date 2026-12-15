#!/usr/bin/env bash
# Compare the live HA Caddy pair configuration against the repository and
# secrets. Exit 0 if no drift, 1 if differences are found, 2 if a node could
# not be checked (unreachable, command failed): then the result is incomplete
# and says nothing about drift.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${CADDY_SECRET_FILE:-$HOME/.secrets/docker-caddy.env}"
CADDY_SRC="$REPO_DIR/config/caddy"

# Per-node facts (scripts/lib/caddy-pair.sh): node and address from the
# inventory.
# shellcheck source=scripts/lib/caddy-pair.sh
source "$REPO_DIR/scripts/lib/caddy-pair.sh"
load_caddy_pair || exit 2

work="$(mktemp -d)" || exit 2
trap 'rm -rf "$work"' EXIT
result=0

# One SSH call per file. Exit 44 means the remote file is missing.
check_file() {
  local id="$1" path="$2" label="${2##*/}" rc=0
  local expected="${3:-$CADDY_SRC/$label}"
  ssh -o BatchMode=yes -o ConnectTimeout=5 "root@${PVE_HOST[$id]}" \
    "pct exec $id -- bash -c 'file=\${ROOT:-}$path; test -f \"\$file\" || exit 44; cat \"\$file\"'" \
    > "$work/live" || rc=$?
  if (( rc == 44 )); then
    echo "DRIFT: $label missing on LXC $id ($path)"
  elif (( rc )); then
    echo "ERROR: cannot check $label on LXC $id (exit $rc)"
    result=2
    return
  elif [[ ! -r $expected ]]; then
    echo "ERROR: cannot read $expected"
    result=2
    return
  elif cmp -s "$expected" "$work/live"; then
    echo "OK: $label on LXC $id"
    return
  else
    echo "DRIFT: $label differs on LXC $id"
    if [[ $label != caddy.env ]]; then diff -u "$expected" "$work/live" || true; fi
  fi
  if (( result == 0 )); then result=1; fi
}

for id in "${CADDY_ORDER[@]}"; do
  generate_keepalived "$id" > "$work/keepalived.conf" || exit 2
  check_file "$id" /etc/caddy/Caddyfile
  check_file "$id" /etc/caddy/caddy.env "$SECRET"
  check_file "$id" /usr/local/sbin/check_caddy.sh
  check_file "$id" /usr/local/sbin/crossroutes.sh
  check_file "$id" /etc/systemd/system/crossroute.service
  check_file "$id" /etc/systemd/system/caddy.service.d/envfile.conf
  check_file "$id" /etc/keepalived/keepalived.conf "$work/keepalived.conf"
done
exit "$result"
