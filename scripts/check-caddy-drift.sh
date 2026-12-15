#!/usr/bin/env bash
# Compare the live HA Caddy pair configuration against the repository and
# secrets. Exit 0 if no drift, 1 if differences are found, 2 if a node could
# not be checked (unreachable, command failed): then the result is incomplete
# and says nothing about drift.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${CADDY_SECRET_FILE:-$HOME/.secrets/docker-caddy.env}"
CADDY_SRC="$REPO_DIR/config/caddy"

# Per-node facts.
declare -A NODE_LXC=(
  [pve-core]=103
  [pve-gpu]=101
)
declare -A LXC_IP=(
  [103]=192.168.1.42
  [101]=192.168.1.40
)
declare -A PEER_IP=(
  [103]=192.168.1.40
  [101]=192.168.1.42
)
declare -A ROUTER_ID=(
  [103]=Caddy103
  [101]=Caddy101
)
declare -A PRIORITY=(
  [103]=150
  [101]=100
)

DRIFT=0
ERROR=0

lxc_run() {
  local pve_host="$1" lxc_id="$2" cmd="$3"
  ssh -o ConnectTimeout=5 "root@$pve_host" "pct exec $lxc_id -- bash -c '$cmd'"
}

generate_keepalived() {
  local lxc_id="$1"
  sed -e "s/router_id Caddy103/router_id ${ROUTER_ID[$lxc_id]}/" \
      -e "s/priority 150/priority ${PRIORITY[$lxc_id]}/" \
      -e "s/unicast_src_ip 192.168.1.42/unicast_src_ip ${LXC_IP[$lxc_id]}/" \
      -e "/unicast_peer {/,/}/s/192.168.1.40/${PEER_IP[$lxc_id]}/" \
      "$CADDY_SRC/keepalived.conf.example"
}

# Compare a repo file to a live file on a node. Args: label lxc_id remote_path local_path
check_file() {
  local label="$1" lxc_id="$2" remote_path="$3" local_path="$4" is_secret="${5:-false}"
  local pve_host=""
  for h in "${!NODE_LXC[@]}"; do
    [ "${NODE_LXC[$h]}" = "$lxc_id" ] && pve_host="$h" && break
  done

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

for lxc_id in 103 101; do
  echo "== Checking LXC $lxc_id =="
  check_file "Caddyfile" "$lxc_id" "/etc/caddy/Caddyfile" "$CADDY_SRC/Caddyfile"
  check_file "caddy.env" "$lxc_id" "/etc/caddy/caddy.env" "$SECRET" true
  check_file "check_caddy.sh" "$lxc_id" "/usr/local/sbin/check_caddy.sh" "$CADDY_SRC/check_caddy.sh"
  check_file "crossroutes.sh" "$lxc_id" "/usr/local/sbin/crossroutes.sh" "$CADDY_SRC/crossroutes.sh"
  check_file "crossroute.service" "$lxc_id" "/etc/systemd/system/crossroute.service" "$CADDY_SRC/crossroute.service"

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
