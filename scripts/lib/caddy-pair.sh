#!/usr/bin/env bash
# caddy-pair.sh — facts about the HA Caddy pair, for deploy-caddy.sh and
# check-caddy-drift.sh (sourced).
#
# Node and address come from the inventory: the guests with role `edge` in
# config/hosts.yaml (rendered from inventory/hosts.yml). Only the keepalived
# roles live here: which LXC is master (priority 150) and which is backup
# (100, deployed first so the VIP holder keeps serving).
#
# After load_caddy_pair:
#   CADDY_ORDER   LXC ids, backup first
#   PVE_HOST[id]  Proxmox node      LXC_IP[id]  address
#   PEER_IP[id]   the other LXC's address
#   ROUTER_ID[id], PRIORITY[id]     keepalived settings
# generate_keepalived ID prints that node's keepalived.conf from
# $CADDY_SRC/keepalived.conf.example.

# shellcheck source=scripts/lib-config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib-config.sh"

CADDY_MASTER=103
CADDY_BACKUP=101
CADDY_ORDER=("$CADDY_BACKUP" "$CADDY_MASTER")
declare -A PVE_HOST=() LXC_IP=() PEER_IP=()
declare -A ROUTER_ID=([$CADDY_MASTER]=Caddy$CADDY_MASTER [$CADDY_BACKUP]=Caddy$CADDY_BACKUP)
declare -A PRIORITY=([$CADDY_MASTER]=150 [$CADDY_BACKUP]=100)

load_caddy_pair() {
  local lines vmid node ip
  lines="$(cfg_guests_role edge)" || return 1
  while read -r vmid node ip; do
    [ -n "$vmid" ] || continue
    PVE_HOST[$vmid]="$node"
    LXC_IP[$vmid]="$ip"
  done <<< "$lines"
  if [ "${#PVE_HOST[@]}" -ne 2 ] || [ -z "${PVE_HOST[$CADDY_MASTER]:-}" ] || [ -z "${PVE_HOST[$CADDY_BACKUP]:-}" ]; then
    echo "caddy-pair: expected role edge guests $CADDY_BACKUP and $CADDY_MASTER in $HOSTS_YAML, got: ${!PVE_HOST[*]}" >&2
    return 1
  fi
  PEER_IP[$CADDY_MASTER]="${LXC_IP[$CADDY_BACKUP]}"
  PEER_IP[$CADDY_BACKUP]="${LXC_IP[$CADDY_MASTER]}"
}

# The example is written for the master; substitute this node's values.
generate_keepalived() {
  local lxc_id="$1" ex="$CADDY_SRC/keepalived.conf.example"
  local src peer
  src="$(sed -nE 's/^\s*unicast_src_ip\s+(\S+).*/\1/p' "$ex")"
  peer="$(sed -nE '/unicast_peer \{/,/\}/s/^\s*([0-9.]+)\s*$/\1/p' "$ex")"
  sed -e "s/router_id Caddy$CADDY_MASTER/router_id ${ROUTER_ID[$lxc_id]}/" \
      -e "s/priority 150/priority ${PRIORITY[$lxc_id]}/" \
      -e "s/unicast_src_ip $src/unicast_src_ip ${LXC_IP[$lxc_id]}/" \
      -e "/unicast_peer {/,/}/s/$peer/${PEER_IP[$lxc_id]}/" \
      "$ex"
}
