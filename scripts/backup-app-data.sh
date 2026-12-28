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
# paths never share a directory: two sources in one directory would let the
# second rsync --delete wipe the first (backup_plan.py rejects collisions).
#
# Docker guests whose label has no postgres dump are stopped (docker compose stop)
# before their data is copied and started afterwards, so SQLite / file-backed
# apps get a consistent snapshot. Sources listed in the guest's backup.pause
# are frozen instead (docker compose pause/unpause): the process keeps its
# memory, so OpenBao stays unsealed, and nothing writes during the copy. k3s PVCs are copied with workloads scaled to 0.
#
# Usage: bash scripts/backup-app-data.sh [--dry-run | --k3s-recover]
#   --k3s-recover  only finish restoring k3s workloads an earlier run left
#                  scaled down or suspended (needs no NAS), then exit
#
# Environment overrides (used by tests/; production uses the defaults):
#   NAS_ROOT                     see lib-paths.sh
#   HOMELAB_INVENTORY_DIR        inventory read by backup_plan.py (default inventory/)
#   BACKUP_LOG_FILE              default /var/log/backup-app-data.log
#   BACKUP_STATE_DIR             default ~/.local/state/homelab-backup
#   K3S_WAIT_TIMEOUT             seconds to wait for k3s pods to stop (180)
#   K3S_POLL_INTERVAL            seconds between those checks (5)
#   K3S_LEASE_WAIT               seconds to wait for the cluster lease (900)

usage() { echo "usage: bash scripts/backup-app-data.sh [--dry-run | --k3s-recover]"; }

# Reject anything unknown: a mistyped --dry-run must never run a real backup.
DRY_RUN=false
K3S_RECOVER=false
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=true ;;
      --k3s-recover) K3S_RECOVER=true ;;
      -h|--help) usage; exit 0 ;;
      *) echo "backup-app-data: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
}

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
LOG_FILE="${BACKUP_LOG_FILE:-/var/log/backup-app-data.log}"
STATE_DIR="${BACKUP_STATE_DIR:-$HOME/.local/state/homelab-backup}"
K3S_WAIT_TIMEOUT="${K3S_WAIT_TIMEOUT:-180}"
K3S_POLL_INTERVAL="${K3S_POLL_INTERVAL:-5}"
K3S_LEASE_WAIT="${K3S_LEASE_WAIT:-900}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

# Keep just the active target. Each finished row goes to backup_snapshot.py.
FAILURES=0
RESULTS=()
CUR_TARGET=""
warn() {
  log "  WARN: $*"
  FAILURES=$((FAILURES + 1))
  if [ -n "$CUR_TARGET" ]; then ERRORS+="$*; "; fi
}

end_target() {
  [ -n "$CUR_TARGET" ] || return 0
  local row
  printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$CUR_TARGET" "$SOURCE" "$FOLDER" \
    "$STARTED" "$(date +%s)" "$ARTIFACT" "$ERRORS"
  RESULTS+=("$row$PARTS")
  CUR_TARGET=""
}

begin_target() { # name source relative-directory
  end_target
  CUR_TARGET="$1" SOURCE="$2" FOLDER="$3"
  STARTED="$(date +%s)"
  ARTIFACT="" ERRORS="" PARTS=""
}

expect_part() { PARTS+=$'\t'"$1"; }
# mark_done dir: stamp a cleanly completed target. Monitoring reads the stamp
# because rsync -a keeps source mtimes, so file times alone look stale.
mark_done() {
  $DRY_RUN && return 0
  [ -n "$ERRORS" ] && return 0
  mkdir -p "$1"
  date +%s > "$1/.last-success.tmp" && mv -f "$1/.last-success.tmp" "$1/.last-success"
}

# ── Exit handling ────────────────────────────────────────────────────────────
# Anything stopped for a consistent copy is restarted if the run dies.
PENDING_STARTS=()
K3S_SCALED=false
K3S_LEASE=false

verb_ing() {
  case "$1" in
    pause|unpause) echo "${1%e}ing" ;;
    stop) echo stopping ;;
    start) echo starting ;;
  esac
}

resume_services() {
  local e target jump cf services verb
  for e in "${PENDING_STARTS[@]}"; do
    IFS='|' read -r target jump cf services verb <<< "$e"
    log "  $(verb_ing "$verb") $cf ($services)"
    ssh_run "$target" "$jump" "docker compose -f '$cf' $verb $services" >>"$LOG_FILE" 2>&1 \
      || warn "${verb^^} FAILED for $cf on $target - manual intervention required"
  done
  PENDING_STARTS=()
}

on_exit() {
  resume_services
  if $K3S_SCALED; then
    log "  run ended with k3s workloads scaled down; restoring"
  fi
  if $K3S_SCALED || $K3S_LEASE; then
    k3s_finish || log "  WARN: k3s restore incomplete - run: bash scripts/backup-app-data.sh --k3s-recover"
  fi
}

preflight() {
  if ! $K3S_RECOVER && ! mountpoint -q "$NAS_ROOT"; then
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
}

# Path -> slug used for destination dir names in BOTH scripts.
# /etc/caddy -> etc_caddy ; /var/lib/caddy -> var_lib_caddy
dir_slug() { echo "$1" | sed -e 's#^/##' -e 's#/#_#g'; }

# Validate every row before the first SSH call. Empty fields shift Bash's tab parser.
load_plan() {
  local rows kind row
  GUESTS=() STANDALONE=() PG_TARGETS=() K3S_NODES=()
  if ! rows="$(python3 "$REPO_DIR/scripts/backup_plan.py" run)"; then
    log "ERROR: the backup plan could not be read from the inventory"
    exit 1
  fi
  if [ -z "$rows" ]; then log "ERROR: the backup plan has no targets"; exit 1; fi
  if ! awk -F'\t' '
    NF != ($1 == "k3s" ? 3 : 7) { exit 1 }
    { for (i=1; i<=NF; i++) if ($i=="") exit 1 }
  ' <<< "$rows"; then
    log "ERROR: malformed line in the backup plan"
    exit 1
  fi
  while IFS=$'\t' read -r kind row; do
    case "$kind" in
      guests) GUESTS+=("$row") ;;
      standalone) STANDALONE+=("$row") ;;
      postgres) PG_TARGETS+=("$row") ;;
      k3s) K3S_NODES+=("$row") ;;
      *) log "ERROR: unknown backup kind: $kind"; exit 1 ;;
    esac
  done <<< "$rows"
  EXPECTED=$(( ${#GUESTS[@]} + ${#STANDALONE[@]} + ${#PG_TARGETS[@]} + ${#K3S_NODES[@]} ))
}

# ── k3s quiesce / restore ────────────────────────────────────────────────────
# App workloads live in `default` and `tools`; every PVC in the cluster is
# there (checked 2026-12-14). kube-system is infrastructure, never touched.
# scripts/k3s_maintenance.py scales Deployments/StatefulSets to 0 and
# suspends CronJobs and active Jobs that mount a PVC, recording each original
# state as an annotation on the object itself (one atomic request each), and
# waits until no pod mounts a PVC. It restores the same way, and leaves a
# workload someone else changed meanwhile as it is, for a person to decide.
# Restore runs once after every node is copied, from the EXIT trap if the run
# dies, and at the start of the next run (or --k3s-recover) if it could not.
#
# The window holds the cluster lease kube-system/homelab-maintenance, which
# deploy-k8s.sh and the Proxmox update playbooks also take, so no deploy or
# node drain can run while workloads are scaled down.
K3S_NAMESPACES=default,tools
K3S_CTL=""           # ssh target for kubectl: the first k3s node that answers
K3S_HOLDER="backup-app-data@$(hostname)-$$"

k3s_tool() { # [options] command [holder]; output goes to the log
  local rc
  python3 "$REPO_DIR/scripts/k3s_maintenance.py" --kubectl "ssh ${SSH_OPTS[*]} $K3S_CTL sudo kubectl" \
    --namespaces "$K3S_NAMESPACES" --poll "$K3S_POLL_INTERVAL" "$@" > "$STATE_DIR/k3s-tool.out" 2>&1 || rc=$?
  while IFS= read -r line; do log "  $line"; done < "$STATE_DIR/k3s-tool.out"
  return "${rc:-0}"
}

k3s_connect() {
  local node
  for node in "${K3S_NODES[@]}"; do
    K3S_CTL="npburney@${node#*$'\t'}"
    k3s_tool ready && return 0
  done
  K3S_CTL=""
  log "  WARN: no k3s node answered kubectl"
  return 1
}

# k3s_quiesce: take the lease, stop the workloads. 0 when PVC data is safe to copy.
k3s_quiesce() {
  local rc=0
  k3s_connect || return 1
  if ! k3s_tool --wait "$K3S_LEASE_WAIT" --duration 7200 lease-acquire "$K3S_HOLDER"; then
    log "  WARN: cluster maintenance lease not taken; nothing was scaled"
    return 1
  fi
  K3S_LEASE=true
  K3S_SCALED=true
  k3s_tool --wait "$K3S_WAIT_TIMEOUT" quiesce || rc=$?
  # 1: not safe, and the tool undid its own changes; 3: some are left.
  [ "$rc" -eq 1 ] && K3S_SCALED=false
  return "$rc"
}

# k3s_finish: restore what a quiesce changed, release the lease. 0 when all is back.
k3s_finish() {
  local rc=0
  if $K3S_SCALED; then
    if k3s_tool restore; then
      K3S_SCALED=false
    else
      rc=1
    fi
  fi
  if $K3S_LEASE; then
    k3s_tool lease-release "$K3S_HOLDER" || log "  WARN: could not release the cluster lease (it expires on its own)"
    K3S_LEASE=false
  fi
  return "$rc"
}

# --k3s-recover: only finish an earlier run's k3s restore, then exit.
k3s_recover_only() {
  log "== k3s: finishing an earlier run's restore =="
  k3s_connect || exit 1
  k3s_tool --wait "$K3S_LEASE_WAIT" --duration 1800 lease-acquire "$K3S_HOLDER" || exit 75
  K3S_LEASE=true
  K3S_SCALED=true
  if k3s_finish; then
    log "k3s: every workload is back to its original state"
    exit 0
  fi
  log "k3s: NEEDS ATTENTION lines above must be resolved by hand"
  exit 1
}

ssh_run() { # target [jump] command...
  local target="$1" jump="$2"; shift 2
  if [ "$jump" != "-" ]; then
    ssh "${SSH_OPTS[@]}" -J "$jump" "$target" "$@"
  else
    ssh "${SSH_OPTS[@]}" "$target" "$@"
  fi
}

ssh_cmd() { # jump: the ssh command line rsync should use ("-" = no jump host)
  if [ "$1" != "-" ]; then echo "ssh ${SSH_OPTS[*]} -J $1"; else echo "ssh ${SSH_OPTS[*]}"; fi
}
# Copy a directory or named volume and record the same path for restore.
# Left out: data/data/trickplay, Jellyfin's seek previews (12 GB). Its nightly
# task regenerates them. capture_owners must skip the same path, or restores
# fail on files the manifest lists and the copy lacks.
copy_dir() { # target jump source destination-base relative-path
  local target="$1" jump="$2" src="$3" dest="$4/$5"
  expect_part "$5"
  log "  rsync $src -> $dest"
  $DRY_RUN && return 0
  mkdir -p "$dest"
  rsync -aHAX --no-owner --no-group --delete --delete-excluded --exclude=/data/data/trickplay/ -e "$(ssh_cmd "$jump")" \
    "$target:$src/" "$dest/" 2>>"$LOG_FILE" || warn "rsync failed for $src (host down or path missing?)"
  capture_owners "$target" "$jump" "$src" "$dest"
}

# capture_owners: record uid|gid|type|relpath for every entry under srcdir.
# The runner cannot chown on the NAS, so this manifest is the ownership record;
# scripts/restore-app-data.sh applies and checks it (restore, drill).
# A name with a newline would split its row, or pass for another one: such
# entries are left out of the manifest.
capture_owners() { # target jump srcdir destdir
  local target="$1" jump="$2" srcdir="$3" destdir="$4" nl=$'\n'
  if ! ssh_run "$target" "$jump" "cd '$srcdir' && find . -name '*$nl*' -prune -o -path ./data/data/trickplay -prune -o -printf '%U|%G|%y|%P\\n'" > "$destdir/.owners" 2>>"$LOG_FILE"; then
    warn "ownership manifest failed for $srcdir"
  fi
}

# remote_compose_file target jump srcdir -> compose file path, or fail.
# The check MUST run on the guest: $srcdir is a path on the remote host and
# does not exist on the backup runner, so a local check would always fail and
# quiescing would silently never happen.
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

# Guests whose own label is a pg_target keep running (dump is the consistent
# artifact); a pg_target with `guest` (inventory/backup.yml) does not count.
# Everyone else is stopped before copying so SQLite/file data is consistent.
pg_label() { # label -> 0 if in PG_TARGETS, 1 otherwise
  local label="$1" e
  for e in "${PG_TARGETS[@]}"; do
    [ "${e%%$'\t'*}" = "$label" ] && return 0
  done
  return 1
}

# Register recovery before stopping a project: even a failed stop can be partial.
hold_project() {
  local target="$1" jump="$2" src="$3" pause="$4" cf running how=stop resume=start
  if ! cf="$(remote_compose_file "$target" "$jump" "$src")"; then
    warn "no compose file on guest at $src; cannot quiesce"
    return 1
  fi
  if ! running="$(ssh_run "$target" "$jump" "docker compose -f '$cf' ps --services --status running" 2>>"$LOG_FILE")"; then
    warn "cannot read running services for $src"
    return 1
  fi
  [ -n "$running" ] || return 0
  running="${running//$'\n'/ }"
  if [[ ,$pause, == *",$src,"* ]]; then how=pause; resume=unpause; fi
  PENDING_STARTS+=("$target|$jump|$cf|$running|$resume")
  log "  $(verb_ing "$how") $src ($running) for consistent snapshot"
  if ! ssh_run "$target" "$jump" "docker compose -f '$cf' $how" >>"$LOG_FILE" 2>&1; then
    warn "$how failed for $src"
    return 1
  fi
}

copy_volumes() {
  local target="$1" jump="$2" base="$3" label="$4" vols v
  if ! vols="$(ssh_run "$target" "$jump" "docker volume ls -q" 2>>"$LOG_FILE")"; then
    warn "cannot list docker volumes on $label; volume data not copied"
    return
  fi
  for v in $vols; do
    [[ $v =~ ^[0-9a-f]{64}$ ]] && continue  # anonymous
    copy_dir "$target" "$jump" "/var/lib/docker/volumes/$v/_data" "$base" "volumes/$v"
  done
}

backup_guests() {
  local entry label ip type jump pause sources target base src
  for entry in "${GUESTS[@]}"; do
    IFS=$'\t' read -r label ip type jump pause sources <<< "$entry"
    target="root@$ip"
    base="$BACKUP_ROOT/$type/$label"
    begin_target "guest:$label" "$target:$sources" "$type/$label"
    ARTIFACT="$base"
    log "== $label ($target) =="
    if [ "$type" = docker ] && ! pg_label "$label" && ! $DRY_RUN; then
      for src in $sources; do
        hold_project "$target" "$jump" "$src" "$pause" || break
      done
    fi
    if [ -n "$ERRORS" ]; then
      log "  copy skipped for $label: not quiesced (previous copy kept)"
    else
      for src in $sources; do
        copy_dir "$target" "$jump" "$src" "$base" "$(dir_slug "$src")"
      done
      if [ "$type" = docker ] && ! $DRY_RUN; then
        copy_volumes "$target" "$jump" "$base" "$label"
      fi
    fi
    resume_services
    mark_done "$base"
  done
}

# ── Standalone hosts (burndev, etc.) ──────────────────────────────────────────
# Processed separately: containers are NOT stopped, so production workloads on
# bare-metal/standalone hosts stay up. Only bind-mounted config/data dirs are
# copied.

# backup_standalone: one target per standalone host; nothing is stopped.
backup_standalone() {
  for entry in "${STANDALONE[@]}"; do
    IFS=$'\t' read -r label ip ssh_user type jump sources <<< "$entry"
    target="$ssh_user@$ip"
    base="$BACKUP_ROOT/$type/$label"
    begin_target "standalone:$label" "$target:$sources" "$type/$label"
    ARTIFACT="$base"
    log "== $label ($target) =="
    for src in $sources; do
      # "sqlite:/path/to/file.db" takes a consistent online snapshot with the
      # SQLite backup API on the host, checks it with PRAGMA integrity_check,
      # then copies the snapshot (a plain rsync of a live database can capture
      # a torn write).
      if [[ "$src" == sqlite:* ]]; then
        db="${src#sqlite:}"
        dest="$base/sqlite_$(dir_slug "$db")"
        snap=".cache/homelab-backup/$(basename "$db")"
        expect_part "sqlite_$(dir_slug "$db")/$(basename "$db")"
        log "  sqlite snapshot $db -> $dest"
        $DRY_RUN && continue
        mkdir -p "$dest"
        if ! ssh_run "$target" "$jump" "mkdir -p .cache/homelab-backup && python3 -c 'import sqlite3,sys; s=sqlite3.connect(\"file:\"+sys.argv[1]+\"?mode=ro\", uri=True); d=sqlite3.connect(sys.argv[2]); s.backup(d); r=d.execute(\"PRAGMA integrity_check\").fetchone()[0]; d.close(); s.close(); sys.exit(0 if r==\"ok\" else \"integrity_check: \"+r)' '$db' '$snap'" 2>>"$LOG_FILE"; then
          warn "sqlite snapshot failed (or failed PRAGMA integrity_check) for $db"
        elif ! rsync -a --no-owner --no-group -e "$(ssh_cmd "$jump")" "$target:$snap" "$dest/" 2>>"$LOG_FILE"; then
          warn "rsync of sqlite snapshot failed for $db"
        fi
        continue
      fi
      copy_dir "$target" "$jump" "$src" "$base" "$(dir_slug "$src")"
    done
    mark_done "$base"
  done
}

# ── Postgres dumps ────────────────────────────────────────────────────────────
# Explicit targets: container, role and scope come from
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
    IFS=$'\t' read -r label ip container user scope database <<< "$entry"
    target="root@$ip"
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
    ARTIFACT="$out"
    log "  OK: $out ($(du -h "$out" | cut -f1))"
    # Retention: names sort by timestamp; drop all but the newest PG_KEEP.
    find "$dest" -maxdepth 1 -name "${prefix}_*.sql" -printf '%f\n' | sort -r \
      | tail -n +$((PG_KEEP + 1)) | while read -r old; do rm -f -- "${dest:?}/${old:?}"; done
  done
}

# ── k3s PVC storage ───────────────────────────────────────────────────────────
# Quiesce and restore: see "k3s quiesce / restore" above.

# backup_k3s: quiesce the cluster once, copy every node's PVC storage, restore.
backup_k3s() {
  if [ "${#K3S_NODES[@]}" -gt 0 ]; then
    end_target
    K3S_READY=false
    if $DRY_RUN; then
      log "== k3s: (dry) would quiesce $K3S_NAMESPACES once for ${#K3S_NODES[@]} nodes =="
    else
      log "== k3s: quiescing $K3S_NAMESPACES =="
      k3s_quiesce && K3S_READY=true
    fi

    for entry in "${K3S_NODES[@]}"; do
      IFS=$'\t' read -r label ip <<< "$entry"
      target="npburney@$ip"
      dest="$BACKUP_ROOT/k8s/$label"
      begin_target "k3s:$label" "$target:/var/lib/rancher/k3s/storage" "k8s/$label"
      ARTIFACT="$dest"
      expect_part .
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
      # root-owned /var/lib/rancher/k3s/storage itself).
      if ! ssh -n "${SSH_OPTS[@]}" "$target" \
          "sudo sh -c 'cd /var/lib/rancher/k3s/storage && find . -name \"*"$'\n'"*\" -prune -o -printf \"%U|%G|%y|%P\\n\"'" > "$dest/.owners" 2>>"$LOG_FILE"; then
        warn "ownership manifest failed for k3s $label"
      fi
    done

    if ! $DRY_RUN && ! k3s_finish; then
      warn "k3s workloads NOT fully restored - see NEEDS ATTENTION above, then: bash scripts/backup-app-data.sh --k3s-recover"
    fi
  fi
}

# Publish snapshots only after services have resumed. pipefail propagates errors.
finish_run() {
  printf '%s\n' "${RESULTS[@]}" | python3 "$REPO_DIR/scripts/backup_snapshot.py" \
    "$BACKUP_ROOT" "$EXPECTED" "$FAILURES" 2>&1 | tee -a "$LOG_FILE"
}

# ── main ─────────────────────────────────────────────────────────────────────
# The run in order. Everything above only defines functions and settings.
main() {
  parse_args "$@"
  if $DRY_RUN && $K3S_RECOVER; then usage >&2; exit 2; fi
  trap on_exit EXIT
  trap 'exit 130' INT TERM
  preflight
  load_plan
  if $K3S_RECOVER; then
    k3s_recover_only
  fi
  backup_guests
  backup_standalone
  backup_postgres
  end_target
  backup_k3s
  end_target
  if $DRY_RUN; then
    log "Dry run complete: ${#GUESTS[@]} guests, ${#STANDALONE[@]} standalone hosts, ${#PG_TARGETS[@]} postgres targets, ${#K3S_NODES[@]} k3s nodes (nothing written)"
    exit 0
  fi
  finish_run
}

main "$@"
