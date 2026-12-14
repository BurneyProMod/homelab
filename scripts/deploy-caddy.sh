#!/usr/bin/env bash
# Deploy the HA Caddy pair configuration from the repository to LXC 101
# (pve-gpu, keepalived backup) and LXC 103 (pve-core, keepalived master).
#
# Usage:
#   bash scripts/deploy-caddy.sh                 # check: stage + validate on both
#                                                # nodes, list what would change;
#                                                # no live file is touched
#   bash scripts/deploy-caddy.sh --apply         # deploy (--reload is an alias)
#   bash scripts/deploy-caddy.sh --apply --node 101
#
# --apply is one operation for the pair: it holds the pair lock
# ($CADDY_PAIR_LOCK, default /run/lock/homelab-caddy-pair.lock on this host,
# the only one with the secrets) from staging to the end, and each node's
# apply holds that node's lock too (exit 75 when either is busy). It first
# stages and validates every candidate on every selected node. Only if all are
# valid does it deploy, one node at a time, backup node first: back up the
# live files that change to /root/caddy-rollback-<ts>/, replace them
# atomically, reload/restart only what changed, and health-check. If a node
# fails, that node is restored from its backup, the restore is verified, and
# the run stops before the next node. The node-side logic is
# scripts/lib/caddy-node.sh.
#
# Rollback by hand on a node: copy /root/caddy-rollback-<ts>/files/<name> back
# to the path in its MANIFEST, then `systemctl daemon-reload` and restart
# caddy and keepalived.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRET="${CADDY_SECRET_FILE:-${HOME}/.secrets/docker-caddy.env}"
CADDY_SRC="${CADDY_SRC:-$REPO_DIR/config/caddy}"
NODE_SCRIPT="$REPO_DIR/scripts/lib/caddy-node.sh"

APPLY=false
ONLY=""
usage() { sed -n '5,10p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --apply|--reload) APPLY=true ;;
    --node) ONLY="${2:-}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# Per-node facts (scripts/lib/caddy-pair.sh): node and address from the
# inventory; keepalived backup first, so the VIP holder keeps serving while
# its peer changes.
# shellcheck source=scripts/lib/caddy-pair.sh
source "$REPO_DIR/scripts/lib/caddy-pair.sh"
load_caddy_pair || exit 2
ORDER=("${CADDY_ORDER[@]}")

if [ -n "$ONLY" ]; then
  [ -n "${PVE_HOST[$ONLY]:-}" ] || { echo "unknown --node '$ONLY' (${CADDY_ORDER[*]})" >&2; exit 2; }
  ORDER=("$ONLY")
fi
[ -f "$SECRET" ] || { echo "ERROR: secrets file not found: $SECRET" >&2; exit 1; }

if $APPLY; then
  PAIR_LOCK="${CADDY_PAIR_LOCK:-/run/lock/homelab-caddy-pair.lock}"
  exec 8> "$PAIR_LOCK" || { echo "cannot open the pair lock $PAIR_LOCK" >&2; exit 2; }
  flock -n 8 || { echo "another Caddy pair deploy is running ($PAIR_LOCK)" >&2; exit 75; }
fi

TS="$(date +%Y%m%d-%H%M%S)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT


# Build the candidate tree for one node in $WORK/<id>.
build_stage() {
  local id="$1" d="$WORK/$1"
  mkdir -p "$d"
  chmod 700 "$d"
  cp "$CADDY_SRC/Caddyfile" "$CADDY_SRC/check_caddy.sh" "$CADDY_SRC/crossroutes.sh" \
     "$CADDY_SRC/crossroute.service" "$d/"
  install -m 600 "$SECRET" "$d/caddy.env"
  generate_keepalived "$id" > "$d/keepalived.conf"
  # Load secrets without --environ (which logs them), and keep the custom
  # Cloudflare-enabled binary outside the apt-owned /usr/bin path.
  cat > "$d/envfile.conf" <<'EOF'
[Service]
EnvironmentFile=/etc/caddy/caddy.env
ExecStart=
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile
ExecReload=
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
EOF
  cat > "$d/MANIFEST" <<'EOF'
# name dest mode
Caddyfile /etc/caddy/Caddyfile 644
caddy.env /etc/caddy/caddy.env 600
check_caddy.sh /usr/local/sbin/check_caddy.sh 755
crossroutes.sh /usr/local/sbin/crossroutes.sh 755
crossroute.service /etc/systemd/system/crossroute.service 644
keepalived.conf /etc/keepalived/keepalived.conf 644
envfile.conf /etc/systemd/system/caddy.service.d/envfile.conf 644
EOF
}

pct_exec() { # id command-string; stdin passes through
  ssh -o BatchMode=yes -o ConnectTimeout=5 "root@${PVE_HOST[$1]}" "pct exec $1 -- $2"
}
upload() {
  tar -C "$WORK/$1" -cf - . | pct_exec "$1" \
    "bash -c 'umask 077; d=\"\${ROOT:-}/root/caddy-stage-$TS\"; rm -rf \"\$d\"; mkdir -p \"\$d\"; tar -C \"\$d\" -xf -'"
}
on_node() { # id action
  pct_exec "$1" "bash -s -- $2 $TS" < "$NODE_SCRIPT"
}

STAGED=()
cleanup_stages() {
  local id
  for id in "${STAGED[@]}"; do on_node "$id" cleanup >/dev/null 2>&1 || true; done
}

# 1. Stage and validate everywhere before changing anything anywhere.
FAILED=0
for id in "${ORDER[@]}"; do
  echo "== LXC $id (${PVE_HOST[$id]}): stage and validate =="
  build_stage "$id"
  if ! upload "$id"; then echo "ERROR: could not stage on LXC $id"; FAILED=1; continue; fi
  STAGED+=("$id")
  on_node "$id" plan || FAILED=1
done
if [ "$FAILED" -ne 0 ]; then
  cleanup_stages
  echo "Validation failed; no live file was changed."
  exit 1
fi
if ! $APPLY; then
  cleanup_stages
  echo "Check only; no live file was changed. To deploy: bash scripts/deploy-caddy.sh --apply"
  exit 0
fi

# 2. Deploy one node at a time; stop at the first failure.
DONE=()
for id in "${ORDER[@]}"; do
  echo "== LXC $id (${PVE_HOST[$id]}): apply =="
  rc=0; on_node "$id" apply || rc=$?
  if [ "$rc" -ne 0 ]; then
    cleanup_stages
    case "$rc" in
      1) echo "ERROR: LXC $id failed; rollback verified (backup: /root/caddy-rollback-$TS)." ;;
      75) echo "ERROR: LXC $id is busy with another Caddy deploy; nothing changed there." ;;
      3) echo "ERROR: LXC $id failed and its rollback could NOT be verified: check it by hand (backup: /root/caddy-rollback-$TS)." ;;
      *) echo "ERROR: LXC $id: apply ended with exit $rc; state unknown, check it by hand (backup: /root/caddy-rollback-$TS)." ;;
    esac
    [ ${#DONE[@]} -gt 0 ] && echo "Already deployed and healthy: LXC ${DONE[*]}. The pair now runs mixed configs; fix and re-run."
    echo "Not attempted: the remaining nodes."
    exit 1
  fi
  DONE+=("$id")
done
cleanup_stages
echo "Caddy deployed to LXC ${DONE[*]} (rollback copies: /root/caddy-rollback-$TS)."
