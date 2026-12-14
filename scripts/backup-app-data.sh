#!/usr/bin/env bash
set -euo pipefail

# Host-aware app-data backup for the current homelab (Proxmox LXCs + 3-node k3s).
# Runs on the ops runner LXC 115 (operations), which has the NAS mount and the
# dedicated backup-runner SSH key (~/.ssh/id_ed25519_backup).
#
# Layout written under $BACKUP_ROOT:
#   docker/<label>/<src-slug>/   compose project dirs (bind-mounted data + configs)
#   docker/<label>/volumes/<name>/   named docker volumes (_data)
#   native/<label>/<src-slug>/   native (non-docker) service data dirs
#   postgres/<label>/  pg_dumpall SQL dumps (crash-consistent, belt & suspenders)
#   k8s/<node>/        local-path PVC storage per k3s node
# Each data dir also carries a .owners manifest (uid|gid|type|relpath) captured
# at backup time, because the unprivileged runner (uid 100000 on the NAS) cannot
# chown on the NFS mount. Restore applies it on the guest side where it runs as
# root. Source dirs are named by path slug (/etc/caddy -> etc_caddy) so distinct
# paths can never collide (the old basename scheme merged /etc/caddy and
# /var/lib/caddy into one "caddy" dir and the second rsync --delete wiped the
# first -- fixed 2026-08-13).
#
# Docker guests not backed by a postgres dump are stopped (docker compose stop)
# before their data is copied and started afterwards, so SQLite / file-backed
# apps get a consistent snapshot. k3s PVCs are copied with workloads scaled to 0.
#
# Usage: bash scripts/backup-app-data.sh [--dry-run]
#
# Environment overrides (used by tests/; production uses the defaults):
#   NAS_ROOT, HOSTS_YAML         see lib-paths.sh / lib-config.sh
#   BACKUP_LOG_FILE              default /var/log/backup-app-data.log
#   BACKUP_STATE_DIR             default ~/.local/state/homelab-backup
#   K3S_WAIT_TIMEOUT             seconds to wait for k3s pods to stop (180)
#   K3S_POLL_INTERVAL            seconds between those checks (5)

usage() { echo "usage: bash scripts/backup-app-data.sh [--dry-run]"; }

# Reject anything unknown: a mistyped --dry-run must never run a real backup.
DRY_RUN=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "backup-app-data: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
source "$REPO_DIR/scripts/lib-config.sh"
LOG_FILE="${BACKUP_LOG_FILE:-/var/log/backup-app-data.log}"
STATE_DIR="${BACKUP_STATE_DIR:-$HOME/.local/state/homelab-backup}"
K3S_WAIT_TIMEOUT="${K3S_WAIT_TIMEOUT:-180}"
K3S_POLL_INTERVAL="${K3S_POLL_INTERVAL:-5}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)
RSYNC_SSH="ssh ${SSH_OPTS[*]}"

FAILURES=0
# Per-target failure tracking: every warn() marks the target being processed,
# so the status file can report how many targets completed cleanly.
declare -A FAILED_TARGETS=()
CUR_TARGET=""
TOTAL_TARGETS=0
warn() {
  log "  WARN: $*"
  FAILURES=$((FAILURES + 1))
  [ -n "$CUR_TARGET" ] && FAILED_TARGETS["$CUR_TARGET"]=1
  return 0
}
begin_target() { CUR_TARGET="$1"; TOTAL_TARGETS=$((TOTAL_TARGETS + 1)); }
# mark_done dir: stamp a cleanly completed target. Monitoring reads the stamp
# because rsync -a keeps source mtimes, so file times alone look stale.
mark_done() {
  $DRY_RUN && return 0
  [ -n "${FAILED_TARGETS[$CUR_TARGET]:-}" ] && return 0
  mkdir -p "$1"
  date +%s > "$1/.last-success.tmp" && mv -f "$1/.last-success.tmp" "$1/.last-success"
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

if ! mountpoint -q "$NAS_ROOT"; then
  log "ERROR: NAS not mounted at $NAS_ROOT. Aborting."
  exit 1
fi

# Path -> slug used for destination dir names in BOTH scripts.
# /etc/caddy -> etc_caddy ; /var/lib/caddy -> var_lib_caddy
dir_slug() { echo "$1" | sed -e 's#^/##' -e 's#/#_#g'; }

# ── Manifest (source of truth: config/hosts.yaml) ─────────────────────────────
# GUESTS entries: label|target|jump|type|source-dirs(space sep)
# type: docker = compose project dirs + named volumes; native = data dirs only
# jump: "-" or "root@192.168.1.40" (caddy LXC 101 bridges to the 10.30.0.0/24 media VLAN)
GUESTS=()
while read -r blabel ip btype bjump sources; do
  [ -n "$blabel" ] || continue
  [ -n "$ip" ] || continue
  GUESTS+=("$blabel|root@$ip|$bjump|$btype|$sources")
done < <(cfg_guests_backup)

# postgres dumps: label|target|container (discovered per guest below)
PG_TARGETS=()
while read -r blabel ip; do
  [ -n "$blabel" ] || continue
  PG_TARGETS+=("$blabel|root@$ip")
done < <(cfg_pg_targets)

# standalone hosts (e.g. burndev) come from hosts.yaml standalone section.
# format: blabel|target|ssh_user|jump|type|sources
STANDALONE=()
while read -r blabel ip ssh_user btype bjump sources; do
  [ -n "$blabel" ] || continue
  [ -n "$ip" ] || continue
  STANDALONE+=("$blabel|$ssh_user@$ip|$ssh_user|$bjump|$btype|$sources")
done < <(cfg_standalone_backup)

# k3s nodes come from hosts.yaml guests with role=k3s.
K3S_NODES=()
while read -r g; do
  [ -n "$g" ] || continue
  local_role="$(echo "$g" | awk '{print $6}')"
  local_name="$(echo "$g" | awk '{print $3}')"
  local_ip="$(echo "$g" | awk '{print $4}')"
  [ "$local_role" = "k3s" ] || continue
  K3S_NODES+=("$local_name|npburney@$local_ip")
done < <(cfg_guests)

# Safety: a configuration-reader failure or an empty inventory must not be
# reported as a successful backup. If we discover nothing to back up, abort.
if [ ${#GUESTS[@]} -eq 0 ] && [ ${#PG_TARGETS[@]} -eq 0 ] && [ ${#STANDALONE[@]} -eq 0 ] && [ ${#K3S_NODES[@]} -eq 0 ]; then
  log "ERROR: no backup targets discovered (config/hosts.yaml empty or unreadable). Aborting."
  exit 1
fi

ssh_run() { # target [jump] command...
  local target="$1" jump="$2"; shift 2
  if [ "$jump" != "-" ]; then
    ssh "${SSH_OPTS[@]}" -J "$jump" "$target" "$@"
  else
    ssh "${SSH_OPTS[@]}" "$target" "$@"
  fi
}

rsync_from() { # target jump src dest
  local target="$1" jump="$2" src="$3" dest="$4"
  if [ "$jump" != "-" ]; then
    rsync -aHAX --no-owner --no-group --delete -e "ssh ${SSH_OPTS[*]} -J $jump" "$target:$src/" "$dest/"
  else
    rsync -aHAX --no-owner --no-group --delete -e "ssh ${SSH_OPTS[*]}" "$target:$src/" "$dest/"
  fi
}

# capture_owners: record uid|gid|type|relpath for every entry under srcdir.
# The runner cannot chown on the NAS, so this manifest is the ownership record;
# restore-app-data.sh applies it on the guest (as root).
capture_owners() { # target jump srcdir destdir
  local target="$1" jump="$2" srcdir="$3" destdir="$4"
  if ! ssh_run "$target" "$jump" "cd '$srcdir' && find . -printf '%U|%G|%y|%P\\n'" > "$destdir/.owners" 2>>"$LOG_FILE"; then
    warn "ownership manifest failed for $srcdir"
  fi
}

# remote_compose_file target jump srcdir -> compose file basename, or empty.
# The check MUST run on the guest: $srcdir is a path on the remote host and
# does not exist on the backup runner (fixed 2026-08-13; previously this ran
# locally so quiescing silently never happened).
remote_compose_file() { # target jump srcdir
  local target="$1" jump="$2" srcdir="$3"
  local name
  if ssh_run "$target" "$jump" "test -f '$srcdir/compose.yaml'" 2>/dev/null; then
    name="compose.yaml"
  elif ssh_run "$target" "$jump" "test -f '$srcdir/docker-compose.yml'" 2>/dev/null; then
    name="docker-compose.yml"
  else
    return 1
  fi
  echo "$srcdir/$name"
}

# Guests that get a postgres dump keep running (dump is the consistent artifact).
# Everyone else is stopped before copying so SQLite/file data is consistent.
pg_label() { # label -> 0 if in PG_TARGETS, 1 otherwise
  local label="$1" e
  for e in "${PG_TARGETS[@]}"; do
    [ "${e%%|*}" = "$label" ] && return 0
  done
  return 1
}

# ── Docker / native guests ────────────────────────────────────────────────────

for entry in "${GUESTS[@]}"; do
  IFS='|' read -r label target jump type sources <<< "$entry"
  base="$BACKUP_ROOT/$type/$label"
  begin_target "guest:$label"
  log "== $label ($target) =="
  stop_again=()   # compose files to restart after copying
  if [ "$type" = "docker" ] && ! pg_label "$label" && ! $DRY_RUN; then
    for src in $sources; do
      cf="$(remote_compose_file "$target" "$jump" "$src")" \
        || { warn "no compose file on guest at $src; cannot quiesce"; continue; }
      log "  stopping $src for consistent snapshot"
      if ! ssh_run "$target" "$jump" "docker compose -f '$cf' stop" 2>>"$LOG_FILE"; then
        warn "stop failed for $src; snapshot may be inconsistent"
      fi
      stop_again+=("$cf")
    done
  fi
  for src in $sources; do
    dest="$base/$(dir_slug "$src")"
    mkdir -p "$dest"
    log "  rsync $src -> $dest"
    if ! $DRY_RUN; then
      if ! rsync_from "$target" "$jump" "$src" "$dest" 2>>"$LOG_FILE"; then
        warn "rsync failed for $src (host down or path missing?)"
      fi
      capture_owners "$target" "$jump" "$src" "$dest"
    fi
  done
  if [ "$type" = "docker" ] && ! $DRY_RUN; then
    vols=$(ssh_run "$target" "$jump" "docker volume ls -q 2>/dev/null | grep -vE '^[0-9a-f]{64}$'" 2>/dev/null || true)
    for v in $vols; do
      vdest="$base/volumes/$v"
      mkdir -p "$vdest"
      log "  volume $v"
      if ! rsync_from "$target" "$jump" "/var/lib/docker/volumes/$v/_data" "$vdest" 2>>"$LOG_FILE"; then
        warn "volume rsync failed for $v"
      fi
      capture_owners "$target" "$jump" "/var/lib/docker/volumes/$v/_data" "$vdest"
    done
  fi
  if [ "${#stop_again[@]}" -gt 0 ]; then
    for cf in "${stop_again[@]}"; do
      if $DRY_RUN; then
        log "  (dry) starting $cf"
        continue
      fi
      log "  starting $cf"
      if ! ssh_run "$target" "$jump" "docker compose -f '$cf' start" 2>>"$LOG_FILE"; then
        warn "START FAILED for $cf - manual intervention required"
      fi
    done
  fi
  mark_done "$base"
done

# ── Standalone hosts (burndev, etc.) ──────────────────────────────────────────
# Processed separately: containers are NOT stopped, so production workloads on
# bare-metal/standalone hosts stay up. Only bind-mounted config/data dirs are
# copied.

for entry in "${STANDALONE[@]}"; do
  IFS='|' read -r label target ssh_user jump type sources <<< "$entry"
  base="$BACKUP_ROOT/$type/$label"
  begin_target "standalone:$label"
  log "== $label ($target) =="
  for src in $sources; do
    # "sqlite:/path/to/file.db" takes a consistent online snapshot with the
    # SQLite backup API on the host, then copies the snapshot (a plain rsync of
    # a live database can capture a torn write).
    if [[ "$src" == sqlite:* ]]; then
      db="${src#sqlite:}"
      dest="$base/sqlite_$(dir_slug "$db")"
      snap=".cache/homelab-backup/$(basename "$db")"
      mkdir -p "$dest"
      log "  sqlite snapshot $db -> $dest"
      if ! $DRY_RUN; then
        if ! ssh_run "$target" "$jump" "mkdir -p .cache/homelab-backup && python3 -c 'import sqlite3,sys; s=sqlite3.connect(\"file:\"+sys.argv[1]+\"?mode=ro\", uri=True); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' '$db' '$snap'" 2>>"$LOG_FILE"; then
          warn "sqlite snapshot failed for $db"
        elif ! rsync -a --no-owner --no-group -e "ssh ${SSH_OPTS[*]}" "$target:$snap" "$dest/" 2>>"$LOG_FILE"; then
          warn "rsync of sqlite snapshot failed for $db"
        fi
      fi
      continue
    fi
    dest="$base/$(dir_slug "$src")"
    mkdir -p "$dest"
    log "  rsync $src -> $dest"
    if ! $DRY_RUN; then
      if ! rsync_from "$target" "$jump" "$src" "$dest" 2>>"$LOG_FILE"; then
        warn "rsync failed for $src (host down or path missing?)"
      fi
      capture_owners "$target" "$jump" "$src" "$dest"
    fi
  done
  mark_done "$base"
done

# ── Postgres dumps ────────────────────────────────────────────────────────────

for entry in "${PG_TARGETS[@]}"; do
  IFS='|' read -r label target <<< "$entry"
  jump="-"   # all pg guests are on the LAN (no jump needed)
  begin_target "postgres:$label"
  log "== $label: postgres dump =="
  if $DRY_RUN; then
    continue
  fi
  container=$(ssh_run "$target" "$jump" "docker ps --format {{.Names}} 2>/dev/null | grep -iE 'postgres|pgsql|db' | head -1" 2>/dev/null || true)
  if [ -z "$container" ]; then
    warn "no postgres container found, skipping dump"
    continue
  fi
  dest="$BACKUP_ROOT/postgres/$label"
  mkdir -p "$dest"
  out="$dest/all_$(date '+%Y%m%d-%H%M%S').sql"
  log "  pg_dumpall from $container"
  if ssh_run "$target" "$jump" "docker exec $container pg_dumpall -U postgres 2>/dev/null" > "$out" && [ -s "$out" ]; then
    log "  OK: $out ($(du -h "$out" | cut -f1))"
    ls -1t "$dest"/all_*.sql 2>/dev/null | tail -n +8 | xargs -r rm -f   # keep last 7
  else
    # Fallback: dump the app-named database with the app-named user.
    rm -f "$out"
    if ssh_run "$target" "$jump" "docker exec $container pg_dump -U $label -d $label 2>/dev/null" > "$out" && [ -s "$out" ]; then
      log "  OK (fallback user): $out ($(du -h "$out" | cut -f1))"
    else
      warn "pg_dumpall/pg_dump failed for $label (raw volume copy still covers this)"
      rm -f "$out"
    fi
  fi
done

# ── k3s PVC storage ───────────────────────────────────────────────────────────
# App workloads live in the `default` and `tools` namespaces (verified 2026-08-13;
# kube-system coredns/local-path-provisioner/metrics-server and kube-state-metrics
# are infrastructure and must NOT be scaled). Workloads are scaled to 0 before
# the rsync so SQLite/PVC data is consistent, then scaled back up.
#
# Recovery state (fixed 2026-12-12): the cluster is quiesced ONCE for all
# nodes. Original replica counts for every namespace are read BEFORE anything
# is scaled and persisted to $STATE_DIR/k3s-replicas.tsv. Restore happens once,
# after every node is copied, and also from an EXIT trap if the run dies. The
# state file is removed only after every workload is restored, so if it is
# still there at the start of a run, a previous run left workloads scaled down.
# Its counts are then reused instead of reading the (zero) live counts. The old
# per-node loop re-read counts after a partial restore and could record 0 as
# "original", and a failed read in `tools` skipped the restore of `default`.

K3S_NAMESPACES=(default tools)
K3S_REPLICA_FILE="$STATE_DIR/k3s-replicas.tsv"
K3S_CTL=""        # ssh target used for kubectl (first k3s node that answers)
K3S_SCALED=false  # true while workloads may be below their original counts

k3s_ssh() { ssh -n "${SSH_OPTS[@]}" "$K3S_CTL" "$@"; }

# k3s_capture FILE: "ns kind name replicas" for every deploy/sts. Fails (and
# writes nothing usable) if any namespace cannot be read or a line is malformed.
k3s_capture() {
  local out="$1" ns line
  : > "$out"
  for ns in "${K3S_NAMESPACES[@]}"; do
    k3s_ssh "sudo kubectl -n $ns get deploy,sts -o jsonpath='{range .items[*]}{.metadata.namespace}{\" \"}{.kind}{\" \"}{.metadata.name}{\" \"}{.spec.replicas}{\"\\n\"}{end}'" \
      >> "$out" 2>>"$LOG_FILE" || return 1
  done
  while read -r line; do
    [ -z "$line" ] && continue
    [[ "$line" =~ ^[a-z0-9.-]+\ (Deployment|StatefulSet)\ [a-z0-9.-]+\ [0-9]+$ ]] || {
      log "  malformed replica line: $line"; return 1; }
  done < "$out"
}

# k3s_restore: scale every recorded workload back to its original count.
# Removes the state file only when all of them succeeded.
k3s_restore() {
  local ns kind name replicas rc=0
  [ -f "$K3S_REPLICA_FILE" ] || { K3S_SCALED=false; return 0; }
  while read -r ns kind name replicas; do
    [ -z "$ns" ] && continue
    kind="$(echo "$kind" | tr '[:upper:]' '[:lower:]')"
    if ! k3s_ssh "sudo kubectl -n $ns scale $kind $name --replicas=$replicas" >>"$LOG_FILE" 2>&1; then
      log "  WARN: could not scale $ns/$name back to $replicas"
      rc=1
    fi
  done < "$K3S_REPLICA_FILE"
  if [ "$rc" -eq 0 ]; then
    rm -f "$K3S_REPLICA_FILE"
    K3S_SCALED=false
    log "  k3s workloads restored to original replica counts"
  else
    log "  WARN: k3s restore incomplete; original counts kept in $K3S_REPLICA_FILE"
  fi
  return "$rc"
}

# k3s_pods_remaining: number of pods still owned by a ReplicaSet/StatefulSet
# in the quiesced namespaces. Prints nothing and fails on a read error.
k3s_pods_remaining() {
  local ns total=0 n
  for ns in "${K3S_NAMESPACES[@]}"; do
    n="$(k3s_ssh "sudo kubectl -n $ns get pods -o json" 2>>"$LOG_FILE" | python3 -c '
import json, sys
pods = json.load(sys.stdin)["items"]
print(sum(1 for p in pods
          if any(o.get("kind") in ("ReplicaSet", "StatefulSet")
                 for o in p["metadata"].get("ownerReferences", []))))
')" || return 1
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    total=$((total + n))
  done
  echo "$total"
}

# k3s_quiesce: capture (or recover) original counts, scale to 0, wait for the
# pods to terminate. Returns 0 only when the PVC data is safe to copy.
k3s_quiesce() {
  local node tmp ns kind name replicas left waited=0
  mkdir -p "$STATE_DIR"
  for node in "${K3S_NODES[@]}"; do
    K3S_CTL="${node#*|}"
    k3s_ssh "sudo kubectl get --raw /readyz" >/dev/null 2>&1 && break
    K3S_CTL=""
  done
  [ -n "$K3S_CTL" ] || { log "  WARN: no k3s node answered kubectl"; return 1; }

  if [ -f "$K3S_REPLICA_FILE" ]; then
    log "  WARN: $K3S_REPLICA_FILE exists: a previous run did not finish restoring; reusing its counts"
  else
    tmp="$K3S_REPLICA_FILE.tmp.$$"
    if ! k3s_capture "$tmp"; then
      rm -f "$tmp"
      log "  WARN: could not read replica counts; nothing was scaled"
      return 1
    fi
    mv -f "$tmp" "$K3S_REPLICA_FILE"
  fi

  K3S_SCALED=true
  while read -r ns kind name replicas; do
    [ -z "$ns" ] && continue
    [ "$replicas" -eq 0 ] && continue
    kind="$(echo "$kind" | tr '[:upper:]' '[:lower:]')"
    if ! k3s_ssh "sudo kubectl -n $ns scale $kind $name --replicas=0" >>"$LOG_FILE" 2>&1; then
      log "  WARN: could not scale down $ns/$name"
      return 1
    fi
  done < "$K3S_REPLICA_FILE"

  while :; do
    if left="$(k3s_pods_remaining)" && [ "$left" -eq 0 ]; then
      return 0
    fi
    if [ "$waited" -ge "$K3S_WAIT_TIMEOUT" ]; then
      log "  WARN: ${left:-unknown} workload pods still present after ${K3S_WAIT_TIMEOUT}s"
      return 1
    fi
    sleep "$K3S_POLL_INTERVAL"
    waited=$((waited + K3S_POLL_INTERVAL))
    [ "$K3S_POLL_INTERVAL" -eq 0 ] && waited=$((waited + 1))
  done
}

# If the run dies while workloads are scaled down, bring them back.
k3s_exit_trap() {
  if $K3S_SCALED; then
    log "  run ended with k3s workloads scaled down; restoring"
    k3s_restore || true
  fi
}
trap k3s_exit_trap EXIT
trap 'exit 130' INT TERM

if [ "${#K3S_NODES[@]}" -gt 0 ]; then
  CUR_TARGET=""
  K3S_READY=false
  if $DRY_RUN; then
    log "== k3s: (dry) would quiesce ${K3S_NAMESPACES[*]} once for ${#K3S_NODES[@]} nodes =="
  else
    log "== k3s: quiescing ${K3S_NAMESPACES[*]} =="
    k3s_quiesce && K3S_READY=true
  fi

  for entry in "${K3S_NODES[@]}"; do
    IFS='|' read -r label target <<< "$entry"
    dest="$BACKUP_ROOT/k8s/$label"
    begin_target "k3s:$label"
    log "== k3s PVCs: $label ($target) =="
    if $DRY_RUN; then
      continue
    fi
    if ! $K3S_READY; then
      warn "k3s workloads not quiesced; PVC backup skipped for $label"
      continue
    fi
    mkdir -p "$dest"
    if ! rsync -aHAX --no-owner --no-group --delete --rsync-path="sudo rsync" -e "ssh ${SSH_OPTS[*]}" \
        "$target:/var/lib/rancher/k3s/storage/" "$dest/" 2>>"$LOG_FILE"; then
      warn "k3s rsync failed for $label"
    fi
    # Ownership manifest (sudo runs the WHOLE command: npburney cannot cd into
    # root-owned /var/lib/rancher/k3s/storage itself -- fixed 2026-08-13).
    if ! ssh -n "${SSH_OPTS[@]}" "$target" \
        "sudo sh -c 'cd /var/lib/rancher/k3s/storage && find . -printf \"%U|%G|%y|%P\\n\"'" > "$dest/.owners" 2>>"$LOG_FILE"; then
      warn "ownership manifest failed for k3s $label"
    fi
  done

  if ! $DRY_RUN && $K3S_SCALED; then
    if ! k3s_restore; then
      warn "k3s workloads NOT fully restored - manual intervention required (see $K3S_REPLICA_FILE)"
    fi
  fi
fi

if $DRY_RUN; then
  log "Dry run complete: ${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone hosts, ${#PG_TARGETS[@]} postgres targets, ${#K3S_NODES[@]} k3s nodes (nothing written)"
  exit 0
fi

SIZE="$(du -sh "$BACKUP_ROOT" 2>/dev/null | cut -f1)"
NOW_EPOCH="$(date +%s)"
EXPECTED_TARGETS=$(( ${#GUESTS[@]} + ${#STANDALONE[@]} + ${#PG_TARGETS[@]} + ${#K3S_NODES[@]} ))
FAILED_LIST="$(printf '%s\n' "${!FAILED_TARGETS[@]}" | sort | tr '\n' ' ')"
COMPLETED_TARGETS=$(( EXPECTED_TARGETS - ${#FAILED_TARGETS[@]} ))
# Every expected target must have been reached, or the run ended early.
[ "$TOTAL_TARGETS" -lt "$EXPECTED_TARGETS" ] && COMPLETED_TARGETS=$(( TOTAL_TARGETS - ${#FAILED_TARGETS[@]} ))
SUCCESS=1
if [ "$FAILURES" -gt 0 ]; then
  log "App-data backup FINISHED WITH $FAILURES FAILURES in ${#FAILED_TARGETS[@]} of $EXPECTED_TARGETS targets: $FAILED_LIST(${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone, ${#PG_TARGETS[@]} pg, ${#K3S_NODES[@]} k3s; $SIZE on disk)"
  SUCCESS=0
else
  log "App-data backup complete (${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone, ${#PG_TARGETS[@]} pg, ${#K3S_NODES[@]} k3s; $SIZE on disk)"
fi

# Write machine-readable status for the monitoring collector.
# last_success only moves on a clean run; a failed run keeps the previous value
# so the "stale" alert measures time since the last good backup.
STATUS_FILE="$NAS_ROOT/backups/homelab/backup-status.json"
LAST_SUCCESS="$NOW_EPOCH"
if [ "$SUCCESS" -eq 0 ]; then
  LAST_SUCCESS="$(python3 -c 'import json,sys
try: print(int(json.load(open(sys.argv[1])).get("last_success", 0)))
except Exception: print(0)' "$STATUS_FILE")"
fi
mkdir -p "$NAS_ROOT/backups/homelab"
# Write to a temp file and rename: the runner may not own an existing status
# file (root squash on the NAS), but it can always replace it in its directory.
cat > "$STATUS_FILE.tmp.$$" <<EOF
{
  "last_attempt": $NOW_EPOCH,
  "last_success": $LAST_SUCCESS,
  "success": $SUCCESS,
  "expected_targets": $EXPECTED_TARGETS,
  "completed_targets": $COMPLETED_TARGETS,
  "failures": $FAILURES,
  "guests": ${#GUESTS[@]},
  "standalone": ${#STANDALONE[@]},
  "postgres": ${#PG_TARGETS[@]},
  "k3s_nodes": ${#K3S_NODES[@]},
  "failed_targets": "$(echo "$FAILED_LIST" | sed 's/ *$//')"
}
EOF
mv -f "$STATUS_FILE.tmp.$$" "$STATUS_FILE"

if [ "$SUCCESS" -eq 0 ]; then
  exit 1
fi
