#!/usr/bin/env bash
# caddy-pair.sh — facts about the HA Caddy pair, for deploy-caddy.sh and
# check-caddy-drift.sh (sourced).
#
# Everything comes from inventory/hosts.yml ($CADDY_INVENTORY): the two guests
# with role `edge`, their node and ip, and per guest
#   keepalived: {router_id: Caddy103, priority: 150}
# The higher priority is the keepalived master; the other node is deployed
# first, so the VIP holder keeps serving while its peer changes.
#
# After load_caddy_pair:
#   CADDY_ORDER   LXC ids, backup first
#   PVE_HOST[id]  Proxmox node      LXC_IP[id]  address
#   PEER_IP[id]   the other LXC's address
#   ROUTER_ID[id], PRIORITY[id]     keepalived settings
# generate_keepalived ID prints that node's keepalived.conf, rendered from
# $CADDY_SRC/keepalived.conf.tmpl; it fails on a placeholder it cannot fill.

CADDY_INVENTORY="${CADDY_INVENTORY:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/inventory/hosts.yml}"

CADDY_ORDER=()
declare -A PVE_HOST=() LXC_IP=() PEER_IP=() ROUTER_ID=() PRIORITY=()

# Prints "id node ip router_id priority" per edge guest, or fails with the
# reason: anything missing, malformed or shared between the two nodes.
_caddy_pair_facts() {
  python3 - "$CADDY_INVENTORY" <<'PY'
import ipaddress, re, sys
import yaml

try:
    inv = yaml.safe_load(open(sys.argv[1])) or {}
except (OSError, yaml.YAMLError) as e:
    sys.exit(f"cannot read {sys.argv[1]}: {e}")
edge = [g for kind in ("lxc", "vm") for g in ((inv.get("guests") or {}).get(kind) or [])
        if (g or {}).get("role") == "edge"]
if len(edge) != 2:
    sys.exit(f"expected 2 guests with role edge, found {len(edge)}")
rows, errors = [], []
for g in edge:
    gid, ka = g.get("id"), g.get("keepalived") or {}
    rid, prio = str(ka.get("router_id", "")), ka.get("priority")
    try:
        ip = str(ipaddress.IPv4Address(str(g.get("ip"))))
    except ValueError:
        errors.append(f"{gid}: ip {g.get('ip')!r} is not an IPv4 address")
        ip = ""
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", rid):
        errors.append(f"{gid}: keepalived.router_id {rid!r} missing or not a plain name")
    if not isinstance(prio, int) or isinstance(prio, bool) or not 1 <= prio <= 254:
        errors.append(f"{gid}: keepalived.priority {prio!r} must be an integer 1-254")
    if not g.get("node") or not isinstance(gid, int):
        errors.append(f"{gid}: id and node are required")
    rows.append((gid, g.get("node"), ip, rid, prio))
for i, what in ((0, "id"), (2, "ip"), (3, "router_id"), (4, "priority")):
    if not errors and rows[0][i] == rows[1][i]:
        errors.append(f"both edge guests have the same {what} ({rows[0][i]})")
if errors:
    sys.exit("; ".join(errors))
for r in sorted(rows, key=lambda r: r[4]):  # lower priority (backup) first
    print(*r)
PY
}

load_caddy_pair() {
  local facts id node ip rid prio
  facts="$(_caddy_pair_facts)" || { echo "caddy-pair: $CADDY_INVENTORY: see above" >&2; return 1; }
  CADDY_ORDER=()
  while read -r id node ip rid prio; do
    CADDY_ORDER+=("$id")
    PVE_HOST[$id]="$node" LXC_IP[$id]="$ip" ROUTER_ID[$id]="$rid" PRIORITY[$id]="$prio"
  done <<< "$facts"
  PEER_IP[${CADDY_ORDER[0]}]="${LXC_IP[${CADDY_ORDER[1]}]}"
  PEER_IP[${CADDY_ORDER[1]}]="${LXC_IP[${CADDY_ORDER[0]}]}"
}

generate_keepalived() {
  local id="$1" t
  [ -n "${PVE_HOST[$id]:-}" ] || { echo "caddy-pair: LXC $id is not an edge guest" >&2; return 1; }
  t="$(cat "$CADDY_SRC/keepalived.conf.tmpl")" || return 1
  t="${t//'${LXC_ID}'/$id}"
  t="${t//'${ROUTER_ID}'/${ROUTER_ID[$id]}}"
  t="${t//'${PRIORITY}'/${PRIORITY[$id]}}"
  t="${t//'${SRC_IP}'/${LXC_IP[$id]}}"
  t="${t//'${PEER_IP}'/${PEER_IP[$id]}}"
  if grep -q '\${' <<< "$t"; then
    echo "caddy-pair: keepalived.conf.tmpl has a placeholder caddy-pair.sh does not fill:" >&2
    grep -n '\${' <<< "$t" >&2
    return 1
  fi
  printf '%s\n' "$t"
}
