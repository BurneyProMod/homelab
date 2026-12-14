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
#   postgres/<label>/  cluster_<ts>.sql (pg_dumpall) or db-<name>_<ts>.sql (pg_dump)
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
# apps get a consistent snapshot. Sources listed in the guest's backup.pause
# are frozen instead (docker compose pause/unpause): the process keeps its
# memory, so OpenBao stays unsealed, and nothing writes during the copy. k3s PVCs are copied with workloads scaled to 0.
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

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

# ── Per-target state ─────────────────────────────────────────────────────────
# Every target (guest:, standalone:, postgres:, k3s:) records its source,
# start/end time, artifact and errors. They go into backup-status.json under
# "targets" so monitoring can tell which target failed and when each last
# succeeded.
FAILURES=0
declare -A FAILED_TARGETS=() T_SOURCE=() T_START=() T_END=() T_ARTIFACT=() T_ERRORS=() T_DIR=()
TARGET_ORDER=()
CUR_TARGET=""
TOTAL_TARGETS=0
warn() {
  log "  WARN: $*"
  FAILURES=$((FAILURES + 1))
  if [ -n "$CUR_TARGET" ]; then
    FAILED_TARGETS["$CUR_TARGET"]=1
    T_ERRORS["$CUR_TARGET"]+="$*; "
  fi
  return 0
}
end_target() {
  [ -n "$CUR_TARGET" ] && T_END["$CUR_TARGET"]="$(date +%s)"
  CUR_TARGET=""
}
begin_target() { # name source dir(relative to BACKUP_ROOT)
  end_target
  T_DIR["$1"]="$3"
  CUR_TARGET="$1"
  TOTAL_TARGETS=$((TOTAL_TARGETS + 1))
  TARGET_ORDER+=("$1")
  T_SOURCE["$1"]="$2"
  T_START["$1"]="$(date +%s)"
}
set_artifact() { [ -n "$CUR_TARGET" ] && T_ARTIFACT["$CUR_TARGET"]="$1"; return 0; }
# mark_done dir: stamp a cleanly completed target. Monitoring reads the stamp
# because rsync -a keeps source mtimes, so file times alone look stale.
mark_done() {
  $DRY_RUN && return 0
  [ -n "${FAILED_TARGETS[$CUR_TARGET]:-}" ] && return 0
  mkdir -p "$1"
  date +%s > "$1/.last-success.tmp" && mv -f "$1/.last-success.tmp" "$1/.last-success"
}

# ── Exit handling ────────────────────────────────────────────────────────────
# Anything stopped for a consistent copy is restarted if the run dies.
# PENDING_STARTS entries: target|jump|compose-file|services(space separated)|how
#   how: stop (resume with start) or pause (resume with unpause)
PENDING_STARTS=()
K3S_SCALED=false
resume_verb() { [ "$1" = pause ] && echo unpause || echo start; }
ing() { case "$1" in stop) echo stopping ;; *e) echo "${1%e}ing" ;; *) echo "${1}ing" ;; esac; }

on_exit() {
  local e target jump cf services how
  for e in "${PENDING_STARTS[@]}"; do
    IFS='|' read -r target jump cf services how <<< "$e"
    log "  run ended with $cf held ($how) on $target; resuming: $services"
    ssh_run "$target" "$jump" "docker compose -f '$cf' $(resume_verb "$how") $services" >>"$LOG_FILE" 2>&1 \
      || log "  WARN: RESUME FAILED for $cf on $target - manual intervention required"
  done
  PENDING_STARTS=()
  if $K3S_SCALED && declare -F k3s_restore >/dev/null; then
    log "  run ended with k3s workloads scaled down; restoring"
    k3s_restore || true
  fi
}
trap on_exit EXIT
trap 'exit 130' INT TERM

if ! mountpoint -q "$NAS_ROOT"; then
  log "ERROR: NAS not mounted at $NAS_ROOT. Aborting."
  exit 1
fi

# One run at a time. Exit 75 (EX_TEMPFAIL) when another run holds the lock;
# no status is written, so monitoring keeps reporting the previous run.
if ! $DRY_RUN; then
  mkdir -p "$STATE_DIR"
  exec 9>"$STATE_DIR/backup-app-data.lock"
  if ! flock -n 9; then
    log "ERROR: another backup-app-data run holds $STATE_DIR/backup-app-data.lock. Aborting."
    exit 75
  fi
fi

# Path -> slug used for destination dir names in BOTH scripts.
# /etc/caddy -> etc_caddy ; /var/lib/caddy -> var_lib_caddy
dir_slug() { echo "$1" | sed -e 's#^/##' -e 's#/#_#g'; }

# ── Manifest (source of truth: config/hosts.yaml) ─────────────────────────────
# Each list is read strictly: a reader failure aborts the run, and the parsed
# target names must equal the rendered backup_targets list exactly.
read_cfg() { # var getter
  local __out
  if ! __out="$("$2")"; then
    log "ERROR: $2 failed reading $HOSTS_YAML. Aborting."
    exit 1
  fi
  printf -v "$1" '%s' "$__out"
}
read_cfg GUEST_LINES cfg_guests_backup
read_cfg PG_LINES cfg_pg_targets
read_cfg STANDALONE_LINES cfg_standalone_backup
read_cfg ALL_GUEST_LINES cfg_guests_strict
read_cfg EXPECTED_LINES cfg_backup_targets

# GUESTS entries: label|target|jump|type|pause(comma sep or -)|source-dirs(space sep)
# type: docker = compose project dirs + named volumes; native = data dirs only
# jump: "-" or "root@192.168.1.40" (caddy LXC 101 bridges to the 10.30.0.0/24 media VLAN)
GUESTS=()
while read -r blabel ip btype bjump bpause sources; do
  [ -n "$blabel" ] && [ -n "$ip" ] || continue
  GUESTS+=("$blabel|root@$ip|$bjump|$btype|$bpause|$sources")
done <<< "$GUEST_LINES"

# PG_TARGETS entries: label|target|container|user|scope|database
PG_TARGETS=()
while read -r blabel ip container user scope database; do
  [ -n "$blabel" ] || continue
  PG_TARGETS+=("$blabel|root@$ip|$container|$user|$scope|$database")
done <<< "$PG_LINES"

# STANDALONE entries: label|target|ssh_user|jump|type|sources
STANDALONE=()
while read -r blabel ip ssh_user btype bjump sources; do
  [ -n "$blabel" ] && [ -n "$ip" ] || continue
  STANDALONE+=("$blabel|$ssh_user@$ip|$ssh_user|$bjump|$btype|$sources")
done <<< "$STANDALONE_LINES"

# K3S_NODES entries: name|npburney@ip (guests with role=k3s)
K3S_NODES=()
while read -r _vmid _node name ip _type role _stack; do
  [ "${role:-}" = "k3s" ] || continue
  K3S_NODES+=("$name|npburney@$ip")
done <<< "$ALL_GUEST_LINES"

discovered="$( {
  for e in "${GUESTS[@]}"; do echo "guest:${e%%|*}"; done
  for e in "${STANDALONE[@]}"; do echo "standalone:${e%%|*}"; done
  for e in "${PG_TARGETS[@]}"; do echo "postgres:${e%%|*}"; done
  for e in "${K3S_NODES[@]}"; do echo "k3s:${e%%|*}"; done
} | sort)"
expected="$(sed '/^$/d' <<< "$EXPECTED_LINES" | sort)"
if [ -z "$expected" ]; then
  log "ERROR: backup_targets in $HOSTS_YAML is empty. Aborting."
  exit 1
fi
if [ "$discovered" != "$expected" ]; then
  log "ERROR: parsed targets differ from backup_targets in $HOSTS_YAML. Aborting."
  log "  missing: $(comm -13 <(echo "$discovered") <(echo "$expected") | tr '\n' ' ')"
  log "  unexpected: $(comm -23 <(echo "$discovered") <(echo "$expected") | tr '\n' ' ')"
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
# a restore must apply it on the guest (as root). No restore tool exists yet.
capture_owners() { # target jump srcdir destdir
  local target="$1" jump="$2" srcdir="$3" destdir="$4"
  if ! ssh_run "$target" "$jump" "cd '$srcdir' && find . -printf '%U|%G|%y|%P\\n'" > "$destdir/.owners" 2>>"$LOG_FILE"; then
    warn "ownership manifest failed for $srcdir"
  fi
}

# remote_compose_file target jump srcdir -> compose file path, or fail.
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
# Quiesce (fixed 2026-12-12): only the services that were running are stopped,
# and only those are started again. If any project cannot be quiesced (no
# compose file, unreadable state, failed stop) the guest's data is NOT copied:
# an inconsistent copy would replace the last consistent one.

# backup_guests: one target per guest: quiesce, copy, restart.
backup_guests() {
  for entry in "${GUESTS[@]}"; do
    IFS='|' read -r label target jump type pause sources <<< "$entry"
    base="$BACKUP_ROOT/$type/$label"
    begin_target "guest:$label" "$target:$sources" "$type/$label"
    set_artifact "$base"
    log "== $label ($target) =="
    quiesced=true
    stopped=()   # target|jump|compose-file|services|how
    if [ "$type" = "docker" ] && ! pg_label "$label" && ! $DRY_RUN; then
      for src in $sources; do
        if ! cf="$(remote_compose_file "$target" "$jump" "$src")"; then
          warn "no compose file on guest at $src; cannot quiesce"
          quiesced=false; break
        fi
        if ! running="$(ssh_run "$target" "$jump" "docker compose -f '$cf' ps --services --status running" 2>>"$LOG_FILE")"; then
          warn "cannot read running services for $src"
          quiesced=false; break
        fi
        running="$(echo "$running" | tr '\n' ' ' | sed 's/ *$//')"
        if [ -z "$running" ]; then
          log "  nothing running in $src"
          continue
        fi
        how=stop
        case ",$pause," in *",$src,"*) how=pause ;; esac
        e="$target|$jump|$cf|$running|$how"
        stopped+=("$e"); PENDING_STARTS+=("$e")
        log "  $(ing "$how") $src ($running) for consistent snapshot"
        if ! ssh_run "$target" "$jump" "docker compose -f '$cf' $how" >>"$LOG_FILE" 2>&1; then
          warn "$how failed for $src"
          quiesced=false; break
        fi
      done
    fi
    if ! $quiesced; then
      warn "copy skipped for $label: not quiesced (previous copy kept)"
    else
      for src in $sources; do
        dest="$base/$(dir_slug "$src")"
        log "  rsync $src -> $dest"
        $DRY_RUN && continue
        mkdir -p "$dest"
        if ! rsync_from "$target" "$jump" "$src" "$dest" 2>>"$LOG_FILE"; then
          warn "rsync failed for $src (host down or path missing?)"
        fi
        capture_owners "$target" "$jump" "$src" "$dest"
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
    fi
    for e in "${stopped[@]}"; do
      IFS='|' read -r _t _j cf services how <<< "$e"
      verb="$(resume_verb "$how")"
      log "  $(ing "$verb") $cf ($services)"
      if ! ssh_run "$target" "$jump" "docker compose -f '$cf' $verb $services" >>"$LOG_FILE" 2>&1; then
        warn "${verb^^} FAILED for $cf - manual intervention required"
      fi
    done
    PENDING_STARTS=()
    mark_done "$base"
  done
}
backup_guests

# ── Standalone hosts (burndev, etc.) ──────────────────────────────────────────
# Processed separately: containers are NOT stopped, so production workloads on
# bare-metal/standalone hosts stay up. Only bind-mounted config/data dirs are
# copied.

# backup_standalone: one target per standalone host; nothing is stopped.
backup_standalone() {
  for entry in "${STANDALONE[@]}"; do
    IFS='|' read -r label target ssh_user jump type sources <<< "$entry"
    base="$BACKUP_ROOT/$type/$label"
    begin_target "standalone:$label" "$target:$sources" "$type/$label"
    set_artifact "$base"
    log "== $label ($target) =="
    for src in $sources; do
      # "sqlite:/path/to/file.db" takes a consistent online snapshot with the
      # SQLite backup API on the host, then copies the snapshot (a plain rsync of
      # a live database can capture a torn write).
      if [[ "$src" == sqlite:* ]]; then
        db="${src#sqlite:}"
        dest="$base/sqlite_$(dir_slug "$db")"
        snap=".cache/homelab-backup/$(basename "$db")"
        log "  sqlite snapshot $db -> $dest"
        $DRY_RUN && continue
        mkdir -p "$dest"
        if ! ssh_run "$target" "$jump" "mkdir -p .cache/homelab-backup && python3 -c 'import sqlite3,sys; s=sqlite3.connect(\"file:\"+sys.argv[1]+\"?mode=ro\", uri=True); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' '$db' '$snap'" 2>>"$LOG_FILE"; then
          warn "sqlite snapshot failed for $db"
        elif ! rsync -a --no-owner --no-group -e "ssh ${SSH_OPTS[*]}" "$target:$snap" "$dest/" 2>>"$LOG_FILE"; then
          warn "rsync of sqlite snapshot failed for $db"
        fi
        continue
      fi
      dest="$base/$(dir_slug "$src")"
      log "  rsync $src -> $dest"
      $DRY_RUN && continue
      mkdir -p "$dest"
      if ! rsync_from "$target" "$jump" "$src" "$dest" 2>>"$LOG_FILE"; then
        warn "rsync failed for $src (host down or path missing?)"
      fi
      capture_owners "$target" "$jump" "$src" "$dest"
    done
    mark_done "$base"
  done
}
backup_standalone

# ── Postgres dumps ────────────────────────────────────────────────────────────
# Explicit targets (fixed 2026-12-12): container, role and scope come from
# inventory/backup.yml. The dump streams into a hidden .partial file, and is
# promoted only when the remote command succeeded AND the dump ends with
# pg_dump's own completion marker. Names say what the file is:
#   cluster_<ts>.sql      pg_dumpall (all databases + roles)
#   db-<name>_<ts>.sql    pg_dump of one database
# The newest PG_KEEP of that pattern are kept. Older all_*.sql files from the
# previous naming are left untouched.
PG_KEEP=7

# backup_postgres: one verified dump per Postgres target.
backup_postgres() {
  for entry in "${PG_TARGETS[@]}"; do
    IFS='|' read -r label target container user scope database <<< "$entry"
    jump="-"   # all pg guests are on the LAN (no jump needed)
    begin_target "postgres:$label" "$target:docker:$container" "postgres/$label"
    log "== $label: postgres $scope dump from $container =="
    $DRY_RUN && continue
    dest="$BACKUP_ROOT/postgres/$label"
    mkdir -p "$dest"
    ts="$(date '+%Y%m%d-%H%M%S')"
    if [ "$scope" = "cluster" ]; then
      prefix="cluster"
      cmd="docker exec $container pg_dumpall -U $user"
      marker="-- PostgreSQL database cluster dump complete"
    else
      prefix="db-$database"
      cmd="docker exec $container pg_dump -U $user -d $database"
      marker="-- PostgreSQL database dump complete"
    fi
    out="$dest/${prefix}_$ts.sql"
    partial="$dest/.${prefix}_$ts.sql.partial"
    if ! ssh_run "$target" "$jump" "$cmd" > "$partial" 2>>"$LOG_FILE"; then
      warn "$scope dump failed for $label ($container)"
      rm -f -- "${partial:?}"
      continue
    fi
    if ! tail -c 4096 "$partial" | grep -qF -- "$marker"; then
      warn "$scope dump for $label is incomplete (no completion marker)"
      rm -f -- "${partial:?}"
      continue
    fi
    mv -f "$partial" "$out"
    set_artifact "$out"
    log "  OK: $out ($(du -h "$out" | cut -f1))"
    # Retention: names sort by timestamp; drop all but the newest PG_KEEP.
    find "$dest" -maxdepth 1 -name "${prefix}_*.sql" -printf '%f\n' | sort -r \
      | tail -n +$((PG_KEEP + 1)) | while read -r old; do rm -f -- "${dest:?}/${old:?}"; done
  done
}
backup_postgres
end_target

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
# K3S_SCALED (set above) is true while workloads may be below their original counts.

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

# on_exit (above) restores the workloads if the run dies while they are scaled down.

# backup_k3s: quiesce the cluster once, copy every node's PVC storage, restore.
backup_k3s() {
  if [ "${#K3S_NODES[@]}" -gt 0 ]; then
    end_target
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
      begin_target "k3s:$label" "$target:/var/lib/rancher/k3s/storage" "k8s/$label"
      set_artifact "$dest"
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
}
backup_k3s

end_target

if $DRY_RUN; then
  log "Dry run complete: ${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone hosts, ${#PG_TARGETS[@]} postgres targets, ${#K3S_NODES[@]} k3s nodes (nothing written)"
  exit 0
fi

# ── Recovery points ──────────────────────────────────────────────────────────
# The mirror in $BACKUP_ROOT is overwritten in place by every run, so on its
# own it holds no history and a failed transfer can leave a target half
# updated. After the mirror is refreshed, a dated recovery point is built:
#
#   snapshots/.partial-<ts>/<dir>   staged here, then renamed to
#   snapshots/<ts>/<dir>            only when every target is in place
#
# rsync --link-dest hard-links files unchanged since the previous recovery
# point, so each point costs only what changed. A target that succeeded this
# run is taken from the mirror ("fresh"); a target that failed is linked from
# the previous recovery point ("carried"), never from the possibly partial
# mirror. SNAPSHOT.json in each point records which is which.
# Retention: the newest point of each of the 7 most recent days that have one,
# plus the newest of each of the 4 most recent ISO weeks. It counts days that
# have points, not calendar days, so a stalled runner never ages out history.
SNAP_ROOT="$NAS_ROOT/backups/homelab/snapshots"
SNAP_NAME=""

snapshot_create() {
  local ts stage prev="" t dir src rc=0 manifest
  mkdir -p "$SNAP_ROOT"
  # Staging dirs left by a crashed run are never valid recovery points.
  find "$SNAP_ROOT" -mindepth 1 -maxdepth 1 -name '.partial-*' -print0 \
    | while IFS= read -r -d '' d; do rm -rf -- "${d:?}"; done
  prev="$(find "$SNAP_ROOT" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9-]+T[0-9]+\(-[0-9]+\)?' -printf '%f\n' | sort | tail -1)"
  local base n=1
  base="$(date '+%Y-%m-%dT%H%M%S')"; ts="$base"
  while [ -e "$SNAP_ROOT/$ts" ]; do ts="$base-$n"; n=$((n + 1)); done
  stage="$SNAP_ROOT/.partial-$ts"
  manifest="$(mktemp)"
  mkdir -p "$stage"
  log "== recovery point $ts (previous: ${prev:-none}) =="
  for t in "${TARGET_ORDER[@]}"; do
    dir="${T_DIR[$t]:-}"
    [ -n "$dir" ] || continue
    if [ -z "${FAILED_TARGETS[$t]:-}" ] && [ -d "$BACKUP_ROOT/$dir" ]; then
      src="$BACKUP_ROOT/$dir"; kind=fresh
    elif [ -n "$prev" ] && [ -d "$SNAP_ROOT/$prev/$dir" ]; then
      src="$SNAP_ROOT/$prev/$dir"; kind="carried:$prev"
    else
      log "  WARN: $t has no good copy to put in recovery point $ts"
      printf '%s\tmissing\t%s\n' "$t" "$dir" >> "$manifest"
      continue
    fi
    mkdir -p "$stage/$dir"
    local link=()
    [ -n "$prev" ] && [ -d "$SNAP_ROOT/$prev/$dir" ] && link=(--link-dest="$SNAP_ROOT/$prev/$dir")
    # --no-owner/--no-group: the runner cannot chown on the NAS (same as the
    # mirror); ownership lives in the .owners manifests that are copied along.
    if ! rsync -aH --no-owner --no-group --delete "${link[@]}" "$src/" "$stage/$dir/" 2>>"$LOG_FILE"; then
      log "  WARN: could not stage $t into recovery point $ts"
      rc=1
      break
    fi
    printf '%s\t%s\t%s\n' "$t" "$kind" "$dir" >> "$manifest"
  done
  if [ "$rc" -eq 0 ]; then
    python3 - "$manifest" "$stage/SNAPSHOT.json" "$ts" <<'PYEOF' || rc=1
import json, sys
targets = {}
for line in open(sys.argv[1]):
    name, kind, d = line.rstrip("\n").split("\t")
    src, _, frm = kind.partition(":")
    targets[name] = {"copy": src, "dir": d, **({"from": frm} if frm else {})}
json.dump({"name": sys.argv[3], "targets": targets}, open(sys.argv[2], "w"), indent=2)
PYEOF
  fi
  rm -f -- "${manifest:?}"
  if [ "$rc" -ne 0 ] || ! mv -T "$stage" "$SNAP_ROOT/$ts"; then
    rm -rf -- "${stage:?}"
    return 1
  fi
  SNAP_NAME="$ts"
  log "  recovery point $ts complete"
}

snapshot_prune() {
  local name
  python3 - "$SNAP_ROOT" <<'PYEOF' | while read -r name; do
import os, re, sys, datetime as dt
root = sys.argv[1]
names = sorted(n for n in os.listdir(root)
               if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{6}(-\d+)?", n)
               and os.path.isdir(os.path.join(root, n)))
if not names:
    sys.exit(0)
def day(n): return dt.date.fromisoformat(n[:10])
newest_per = lambda key: {key(n): n for n in names}  # names sorted: last wins
daily = newest_per(day)
weekly = newest_per(lambda n: day(n).isocalendar()[:2])
keep = set(daily[d] for d in sorted(daily)[-7:]) | set(weekly[w] for w in sorted(weekly)[-4:])
keep.add(names[-1])
for n in names:
    if n not in keep:
        print(n)
PYEOF
    [[ "$name" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}(-[0-9]+)?$ ]] || continue
    log "  pruning recovery point $name"
    rm -rf -- "${SNAP_ROOT:?}/${name:?}"
  done
}

if ! snapshot_create; then
  warn "recovery point could not be created; previous points are unchanged"
else
  snapshot_prune || warn "recovery point pruning failed"
fi

SIZE="$(du -sh "$BACKUP_ROOT" 2>/dev/null | cut -f1)"
NOW_EPOCH="$(date +%s)"
EXPECTED_TARGETS=$(( ${#GUESTS[@]} + ${#STANDALONE[@]} + ${#PG_TARGETS[@]} + ${#K3S_NODES[@]} ))
FAILED_LIST="$(printf '%s\n' "${!FAILED_TARGETS[@]}" | sort | tr '\n' ' ' | sed 's/ *$//')"
COMPLETED_TARGETS=$(( EXPECTED_TARGETS - ${#FAILED_TARGETS[@]} ))
# Every expected target must have been reached, or the run ended early.
[ "$TOTAL_TARGETS" -lt "$EXPECTED_TARGETS" ] && COMPLETED_TARGETS=$(( TOTAL_TARGETS - ${#FAILED_TARGETS[@]} ))
SUCCESS=1
if [ "$FAILURES" -gt 0 ]; then
  log "App-data backup FINISHED WITH $FAILURES FAILURES in ${#FAILED_TARGETS[@]} of $EXPECTED_TARGETS targets: $FAILED_LIST (${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone, ${#PG_TARGETS[@]} pg, ${#K3S_NODES[@]} k3s; $SIZE on disk)"
  SUCCESS=0
else
  log "App-data backup complete (${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone, ${#PG_TARGETS[@]} pg, ${#K3S_NODES[@]} k3s; $SIZE on disk)"
fi

# Machine-readable status for the monitoring collector.
# last_success only moves on a clean run; a failed run keeps the previous value
# so the "stale" alert measures time since the last good backup. The same rule
# applies per target under "targets".
STATUS_FILE="$NAS_ROOT/backups/homelab/backup-status.json"
mkdir -p "$NAS_ROOT/backups/homelab"
TARGET_TSV="$(mktemp)"
for t in "${TARGET_ORDER[@]}"; do
  r=ok; [ -n "${FAILED_TARGETS[$t]:-}" ] && r=failed
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$t" "$r" "${T_SOURCE[$t]:-}" "${T_START[$t]:-0}" \
    "${T_END[$t]:-0}" "${T_ARTIFACT[$t]:-}" "${T_ERRORS[$t]:-}" >> "$TARGET_TSV"
done
# Written to a temp file and renamed: the runner may not own an existing status
# file (root squash on the NAS), but it can always replace it in its directory.
python3 - "$STATUS_FILE" "$TARGET_TSV" "$NOW_EPOCH" "$SUCCESS" "$EXPECTED_TARGETS" \
  "$COMPLETED_TARGETS" "$FAILURES" "${#GUESTS[@]}" "${#STANDALONE[@]}" "${#PG_TARGETS[@]}" \
  "${#K3S_NODES[@]}" "$FAILED_LIST" "$SNAP_NAME" <<'PYEOF'
import json, os, sys
(path, tsv, now, success, expected, completed, failures,
 guests, standalone, pg, k3s, failed_list, snap) = sys.argv[1:]
now, success = int(now), int(success)
try:
    prev = json.load(open(path))
except Exception:
    prev = {}
prev_targets = prev.get("targets") or {}
targets = {}
for line in open(tsv):
    name, result, source, started, finished, artifact, errors = line.rstrip("\n").split("\t")
    last = prev_targets.get(name, {}).get("last_success")
    targets[name] = {
        "result": result,
        "source": source,
        "started": int(started),
        "finished": int(finished),
        "artifact": artifact,
        "errors": errors.rstrip("; "),
        "last_success": int(finished) if result == "ok" else last,
    }
status = {
    "last_attempt": now,
    "last_success": now if success else int(prev.get("last_success", 0) or 0),
    "success": success,
    "expected_targets": int(expected),
    "completed_targets": int(completed),
    "failures": int(failures),
    "guests": int(guests),
    "standalone": int(standalone),
    "postgres": int(pg),
    "k3s_nodes": int(k3s),
    "failed_targets": failed_list,
    "latest_snapshot": snap or prev.get("latest_snapshot"),
    "snapshot_created": bool(snap),
    "targets": targets,
}
tmp = f"{path}.tmp.{os.getpid()}"
with open(tmp, "w") as f:
    json.dump(status, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PYEOF
rm -f -- "${TARGET_TSV:?}"

if [ "$SUCCESS" -eq 0 ]; then
  exit 1
fi
