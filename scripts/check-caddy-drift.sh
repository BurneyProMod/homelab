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

DRIFT=0
ERROR=0

lxc_run() {
  local pve_host="$1" lxc_id="$2" cmd="$3"
  ssh -o ConnectTimeout=5 "root@$pve_host" "pct exec $lxc_id -- bash -c '$cmd'"
}


# Compare a repo file to a live file on a node. Args: label lxc_id remote_path local_path
check_file() {
  local label="$1" lxc_id="$2" remote_path="$3" local_path="$4" is_secret="${5:-false}"
  local pve_host="${PVE_HOST[$lxc_id]}"

  # ROOT is unset on the nodes; tests point it at a sandbox tree.
  local rc=0 tmp
  lxc_run "$pve_host" "$lxc_id" "test -f \${ROOT:-}$remote_path" || rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "DRIFT: $label missing on LXC $lxc_id ($remote_path)"
    DRIFT=1
    return
  elif [ "$rc" -ne 0 ]; then
    echo "ERROR: cannot check $label on LXC $lxc_id (exit $rc)"
    ERROR=1
    return
  fi

  tmp="$(mktemp)"
  if ! lxc_run "$pve_host" "$lxc_id" "cat \${ROOT:-}$remote_path" > "$tmp"; then
    echo "ERROR: cannot read $label on LXC $lxc_id"
    ERROR=1
    rm -f "$tmp"
    return
  fi
  if ! diff -q "$local_path" "$tmp" >/dev/null 2>&1; then
    echo "DRIFT: $label differs on LXC $lxc_id"
    if [ "$is_secret" != "true" ]; then
      diff -u "$local_path" "$tmp" || true
    fi
    DRIFT=1
  else
    echo "OK: $label on LXC $lxc_id"
  fi
  rm -f "$tmp"
}

for lxc_id in "${CADDY_ORDER[@]}"; do
  echo "== Checking LXC $lxc_id =="
  check_file "Caddyfile" "$lxc_id" "/etc/caddy/Caddyfile" "$CADDY_SRC/Caddyfile"
  check_file "caddy.env" "$lxc_id" "/etc/caddy/caddy.env" "$SECRET" true
  check_file "check_caddy.sh" "$lxc_id" "/usr/local/sbin/check_caddy.sh" "$CADDY_SRC/check_caddy.sh"
  check_file "crossroutes.sh" "$lxc_id" "/usr/local/sbin/crossroutes.sh" "$CADDY_SRC/crossroutes.sh"
  check_file "crossroute.service" "$lxc_id" "/etc/systemd/system/crossroute.service" "$CADDY_SRC/crossroute.service"

  check_file "envfile.conf" "$lxc_id" "/etc/systemd/system/caddy.service.d/envfile.conf" "$CADDY_SRC/envfile.conf"

  # keepalived.conf is generated per-node.
  tmp_kv="$(mktemp)"
  generate_keepalived "$lxc_id" > "$tmp_kv"
  check_file "keepalived.conf" "$lxc_id" "/etc/keepalived/keepalived.conf" "$tmp_kv"
  rm -f "$tmp_kv"
done

if [ "$ERROR" -eq 1 ]; then
  echo "Check incomplete: see ERROR lines (exit 2, drift unknown)."
  exit 2
fi
if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for Caddy HA pair."
else
  echo "Drift detected. Run: bash scripts/deploy-caddy.sh"
  exit 1
fi
