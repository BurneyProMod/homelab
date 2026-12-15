#!/usr/bin/env bash
# Deploy the HA Caddy pair configuration from the repository to LXC 103
# (pve-core) and LXC 101 (pve-gpu).
#
# Usage:
#   bash scripts/deploy-caddy.sh           # stage config, validate, no reload
#   bash scripts/deploy-caddy.sh --reload  # stage config, validate, reload services

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${HOME}/.secrets/docker-caddy.env"
RELOAD=false
[ "${1:-}" = "--reload" ] && RELOAD=true

if [ ! -f "$SECRET" ]; then
  echo "ERROR: secrets file not found: $SECRET"
  exit 1
fi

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

CADDY_SRC="$REPO_DIR/config/caddy"

# Run a shell command inside an LXC via pct exec on its Proxmox host.
# Arguments: pve_host lxc_id command_string
lxc_run() {
  local pve_host="$1" lxc_id="$2" cmd="$3"
  ssh -o ConnectTimeout=5 "root@$pve_host" "pct exec $lxc_id -- bash -c '$cmd'"
}

# Copy a local file into an LXC path. Arguments: pve_host lxc_id local_path remote_path mode
lxc_copy() {
  local pve_host="$1" lxc_id="$2" local_path="$3" remote_path="$4" mode="$5"
  ssh -o ConnectTimeout=5 "root@$pve_host" "pct exec $lxc_id -- bash -c 'cat > $remote_path'" < "$local_path"
  lxc_run "$pve_host" "$lxc_id" "chmod $mode $remote_path"
}

# Generate keepalived.conf for a given LXC id.
generate_keepalived() {
  local lxc_id="$1"
  sed -e "s/router_id Caddy103/router_id ${ROUTER_ID[$lxc_id]}/" \
      -e "s/priority 150/priority ${PRIORITY[$lxc_id]}/" \
      -e "s/unicast_src_ip 192.168.1.42/unicast_src_ip ${LXC_IP[$lxc_id]}/" \
      -e "/unicast_peer {/,/}/s/192.168.1.40/${PEER_IP[$lxc_id]}/" \
      "$CADDY_SRC/keepalived.conf.example"
}

# Deploy to one node. Args: pve_host lxc_id
deploy_node() {
  local pve_host="$1" lxc_id="$2"

  echo "== Deploying to LXC $lxc_id on $pve_host =="

  # Ensure target directories exist.
  lxc_run "$pve_host" "$lxc_id" 'mkdir -p /etc/caddy /usr/local/bin /usr/local/sbin /etc/keepalived /etc/systemd/system/caddy.service.d'

  # The apt-owned /usr/bin/caddy does not include the Cloudflare DNS provider.
  if ! lxc_run "$pve_host" "$lxc_id" 'test -x /usr/local/bin/caddy && /usr/local/bin/caddy list-modules | grep -qFx dns.providers.cloudflare'; then
    echo "ERROR: /usr/local/bin/caddy with dns.providers.cloudflare is required on LXC $lxc_id"
    return 1
  fi

  # Copy Caddyfile.
  lxc_copy "$pve_host" "$lxc_id" "$CADDY_SRC/Caddyfile" /etc/caddy/Caddyfile 644

  # Copy environment file from secrets.
  lxc_copy "$pve_host" "$lxc_id" "$SECRET" /etc/caddy/caddy.env 600

  # Copy helper scripts.
  lxc_copy "$pve_host" "$lxc_id" "$CADDY_SRC/check_caddy.sh" /usr/local/sbin/check_caddy.sh 755
  lxc_copy "$pve_host" "$lxc_id" "$CADDY_SRC/crossroutes.sh" /usr/local/sbin/crossroutes.sh 755

  # Copy systemd oneshot service.
  lxc_copy "$pve_host" "$lxc_id" "$CADDY_SRC/crossroute.service" /etc/systemd/system/crossroute.service 644

  # Generate and copy per-node keepalived config.
  generate_keepalived "$lxc_id" | ssh -o ConnectTimeout=5 "root@$pve_host" "pct exec $lxc_id -- bash -c 'cat > /etc/keepalived/keepalived.conf'"
  lxc_run "$pve_host" "$lxc_id" 'chmod 644 /etc/keepalived/keepalived.conf'

  # Load secrets without --environ (which logs them), and keep the custom
  # Cloudflare-enabled binary outside the apt-owned /usr/bin path.
  lxc_run "$pve_host" "$lxc_id" 'cat > /etc/systemd/system/caddy.service.d/envfile.conf <<EOF
[Service]
EnvironmentFile=/etc/caddy/caddy.env
ExecStart=
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile
ExecReload=
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
EOF'
  lxc_run "$pve_host" "$lxc_id" 'chmod 644 /etc/systemd/system/caddy.service.d/envfile.conf'

  # Validate Caddyfile with secrets loaded from caddy.env.
  if ! lxc_run "$pve_host" "$lxc_id" 'set -a; . /etc/caddy/caddy.env; set +a; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1'; then
    echo "ERROR: Caddyfile validation failed on LXC $lxc_id"
    lxc_run "$pve_host" "$lxc_id" 'set -a; . /etc/caddy/caddy.env; set +a; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile'
    return 1
  fi

  if $RELOAD; then
    echo "Reloading services on LXC $lxc_id..."
    lxc_run "$pve_host" "$lxc_id" 'systemctl daemon-reload'
    lxc_run "$pve_host" "$lxc_id" 'systemctl reload caddy || systemctl restart caddy'
    lxc_run "$pve_host" "$lxc_id" 'systemctl reload keepalived || systemctl restart keepalived'
    lxc_run "$pve_host" "$lxc_id" 'systemctl enable crossroute'
    lxc_run "$pve_host" "$lxc_id" 'systemctl restart crossroute'
  fi

  echo "OK: LXC $lxc_id deployed."
}

# Deploy to both nodes.
deploy_node pve-core 103
deploy_node pve-gpu 101

if $RELOAD; then
  echo "Caddy pair reloaded."
else
  echo "Config staged. To reload services, run: bash scripts/deploy-caddy.sh --reload"
fi
