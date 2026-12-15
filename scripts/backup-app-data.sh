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
# Docker guests not backed by a postgres dump are stopped (docker compose stop)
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

# ── Per-target state ─────────────────────────────────────────────────────────
# Every target (guest:, standalone:, postgres:, k3s:) records its source,
# start/end time, artifact and errors. They go into backup-status.json under
# "targets" so monitoring can tell which target failed and when each last
# succeeded.
FAILURES=0
declare -A FAILED_TARGETS=() T_SOURCE=() T_START=() T_END=() T_ARTIFACT=() T_ERRORS=() T_DIR=() T_PARTS=()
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
# expect_part rel: something the current target's copy must contain, relative
# to the target dir. SNAPSHOT.json records these, so restore_checks.py can tell
# that one is gone instead of only checking what survived.
expect_part() { T_PARTS["$CUR_TARGET"]+="$1"$'\n'; }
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
K3S_SCALED=false     # true while a k3s quiesce may have left changes to undo
K3S_LEASE=false      # true while this run holds the cluster maintenance lease
resume_verb() { [ "$1" = pause ] && echo unpause || echo start; }
# The log word for each docker compose verb used here.
verb_ing() { case "$1" in stop) echo stopping ;; pause) echo pausing ;; start) echo starting ;; unpause) echo unpausing ;; esac; }

on_exit() {
  local e target jump cf services how
  for e in "${PENDING_STARTS[@]}"; do
    IFS='|' read -r target jump cf services how <<< "$e"
    log "  run ended with $cf held ($how) on $target; resuming: $services"
    ssh_run "$target" "$jump" "docker compose -f '$cf' $(resume_verb "$how") $services" >>"$LOG_FILE" 2>&1 \
      || log "  WARN: RESUME FAILED for $cf on $target - manual intervention required"
  done
  PENDING_STARTS=()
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

# ── Plan (source of truth: inventory/, through scripts/backup_plan.py) ─────────
# One planner call per list; any inventory problem fails the planner, and so
# the whole run, before anything is touched. Each list keeps the planner's own
# lines: fields are tab-separated and never empty ("-" for none), so
# `IFS=$'\t' read` keeps every field in place. A line with the wrong number of
# fields, or an empty one, aborts the run rather than shifting what follows.
plan() { # array kind fields
  local __out __bad
  if ! __out="$(python3 "$REPO_DIR/scripts/backup_plan.py" "$2")"; then
    log "ERROR: the backup plan ($2) could not be read from the inventory. Aborting."
    exit 1
  fi
  __bad="$(awk -F'\t' -v n="$3" '$0 != "" { bad = NF != n; for (i = 1; i <= NF; i++) if ($i == "") bad = 1; if (bad) print }' <<< "$__out")"
  if [ -n "$__bad" ]; then
    log "ERROR: malformed line in the backup plan ($2): $(head -1 <<< "$__bad"). Aborting."
    exit 1
  fi
  mapfile -t "$1" < <(sed '/^$/d' <<< "$__out")
}
load_plan() {
  plan GUESTS guests 6           # label ip type jump pause sources
  plan STANDALONE standalone 6   # label ip ssh_user type jump sources
  plan PG_TARGETS postgres 6     # label ip container user scope database
  plan K3S_NODES k3s 2           # name ip
  plan EXPECTED targets 1        # kind:label

  # The lists must cover exactly the planner's own target list.
  local discovered expected
  discovered="$( {
    for e in "${GUESTS[@]}"; do echo "guest:${e%%$'\t'*}"; done
    for e in "${STANDALONE[@]}"; do echo "standalone:${e%%$'\t'*}"; done
    for e in "${PG_TARGETS[@]}"; do echo "postgres:${e%%$'\t'*}"; done
    for e in "${K3S_NODES[@]}"; do echo "k3s:${e%%$'\t'*}"; done
  } | LC_ALL=C sort)"
  expected="$(printf '%s\n' "${EXPECTED[@]}" | sed '/^$/d' | LC_ALL=C sort)"
  if [ -z "$expected" ]; then
    log "ERROR: the backup plan has no targets. Aborting."
    exit 1
  fi
  if [ "$discovered" != "$expected" ]; then
    log "ERROR: parsed targets differ from the planner's target list. Aborting."
    log "  missing: $(comm -13 <(echo "$discovered") <(echo "$expected") | tr '\n' ' ')"
    log "  unexpected: $(comm -23 <(echo "$discovered") <(echo "$expected") | tr '\n' ' ')"
    exit 1
  fi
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
rsync_from() { # target jump src dest
  local target="$1" jump="$2" src="$3" dest="$4"
  rsync -aHAX --no-owner --no-group --delete -e "$(ssh_cmd "$jump")" "$target:$src/" "$dest/"
}

# capture_owners: record uid|gid|type|relpath for every entry under srcdir.
# The runner cannot chown on the NAS, so this manifest is the ownership record;
# scripts/restore-app-data.sh applies and checks it (restore, drill).
# A name with a newline would split its row, or pass for another one: such
# entries are left out of the manifest.
capture_owners() { # target jump srcdir destdir
  local target="$1" jump="$2" srcdir="$3" destdir="$4" nl=$'\n'
  if ! ssh_run "$target" "$jump" "cd '$srcdir' && find . -name '*$nl*' -prune -o -printf '%U|%G|%y|%P\\n'" > "$destdir/.owners" 2>>"$LOG_FILE"; then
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

# Guests that get a postgres dump keep running (dump is the consistent artifact).
# Everyone else is stopped before copying so SQLite/file data is consistent.
pg_label() { # label -> 0 if in PG_TARGETS, 1 otherwise
  local label="$1" e
  for e in "${PG_TARGETS[@]}"; do
    [ "${e%%$'\t'*}" = "$label" ] && return 0
  done
  return 1
}

# ── Docker / native guests ────────────────────────────────────────────────────
# Quiesce: only the services that were running are stopped,
# and only those are started again. If any project cannot be quiesced (no
# compose file, unreadable state, failed stop) the guest's data is NOT copied:
# an inconsistent copy would replace the last consistent one.

# backup_guests: one target per guest: quiesce, copy, restart.
backup_guests() {
  for entry in "${GUESTS[@]}"; do
    IFS=$'\t' read -r label ip type jump pause sources <<< "$entry"
    target="root@$ip"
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
        log "  $(verb_ing "$how") $src ($running) for consistent snapshot"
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
        expect_part "$(dir_slug "$src")"
        log "  rsync $src -> $dest"
        $DRY_RUN && continue
        mkdir -p "$dest"
        if ! rsync_from "$target" "$jump" "$src" "$dest" 2>>"$LOG_FILE"; then
          warn "rsync failed for $src (host down or path missing?)"
        fi
        capture_owners "$target" "$jump" "$src" "$dest"
      done
      if [ "$type" = "docker" ] && ! $DRY_RUN; then
        # A failed listing is a failed target, never "no volumes": otherwise the
        # run reports the guest fresh while its volume copies are a day old.
        if ! vols="$(ssh_run "$target" "$jump" "docker volume ls -q" 2>>"$LOG_FILE")"; then
          warn "cannot list docker volumes on $label; volume data not copied"
          vols=""
        fi
        # Anonymous volumes (64 hex chars) belong to no compose service.
        for v in $(grep -vE '^[0-9a-f]{64}$' <<< "$vols" || true); do
          vdest="$base/volumes/$v"
          expect_part "volumes/$v"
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
      log "  $(verb_ing "$verb") $cf ($services)"
      if ! ssh_run "$target" "$jump" "docker compose -f '$cf' $verb $services" >>"$LOG_FILE" 2>&1; then
        warn "${verb^^} FAILED for $cf - manual intervention required"
      fi
    done
    PENDING_STARTS=()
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
    set_artifact "$base"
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
      dest="$base/$(dir_slug "$src")"
      expect_part "$(dir_slug "$src")"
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
    set_artifact "$out"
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
      set_artifact "$dest"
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
      printf '%s\tmissing\t%s\t\n' "$t" "$dir" >> "$manifest"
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
    printf '%s\t%s\t%s\t%s\n' "$t" "$kind" "$dir" "$(printf '%s' "${T_PARTS[$t]:-}" | tr '\n' '\037')" >> "$manifest"
  done
  if [ "$rc" -eq 0 ]; then
    python3 - "$manifest" "$stage/SNAPSHOT.json" "$ts" "${prev:+$SNAP_ROOT/$prev/SNAPSHOT.json}" <<'PYEOF' || rc=1
import json, sys
try:
    previous = json.load(open(sys.argv[4]))["targets"]
except (OSError, ValueError, KeyError):
    previous = {}
targets = {}
for line in open(sys.argv[1]):
    name, kind, d, parts = line.rstrip("\n").split("\t")
    src, _, frm = kind.partition(":")
    targets[name] = {"copy": src, "dir": d, **({"from": frm} if frm else {})}
    if src == "fresh":
        targets[name]["parts"] = [p for p in parts.split("\x1f") if p]
    elif src == "carried" and "parts" in previous.get(name, {}):
        # A carried copy is the older one: expect what it held, not today's plan.
        targets[name]["parts"] = previous[name]["parts"]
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

# finish_run: recovery point, summary and backup-status.json; exit 1 if any
# target failed.
finish_run() {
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
}

# ── main ─────────────────────────────────────────────────────────────────────
# The run in order. Everything above only defines functions and settings.
main() {
  parse_args "$@"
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
