#!/usr/bin/env bash
set -euo pipefail

# Inspect, verify and restore app-data recovery points written by
# backup-app-data.sh ($NAS_ROOT/backups/homelab/snapshots/<point>/).
#
#   restore-app-data.sh list
#   restore-app-data.sh verify [POINT]
#       Read-only integrity check of a point (default: newest). Fails when a
#       target or anything SNAPSHOT.json records for it is missing, an .owners
#       manifest is absent, empty, malformed or names a path outside its
#       directory, or a path listed in it is absent, a Postgres dump lacks pg_dump's
#       completion marker, or a SQLite snapshot fails PRAGMA integrity_check.
#       It reads the backup tree; it restores nothing.
#   restore-app-data.sh restore POINT TARGET [SOURCE] [--to PATH] [--apply]
#       TARGET is a name from SNAPSHOT.json (guest:LABEL, standalone:LABEL,
#       postgres:LABEL). Without --apply only the plan is printed.
#       SOURCE is what the inventory lists for the target:
#         /path           copied to /path.restored-<ts> on its host (or --to
#                         PATH); ownership from .owners is applied there (root,
#                         or sudo -n for a non-root login) and then checked
#         volume:NAME     the docker volume's data, to
#                         /var/lib/docker/volumes/NAME/_data.restored-<ts>
#         sqlite:/path    the snapshot, to /path.restored-<ts>, then
#                         PRAGMA integrity_check on the host
#       The destination must not exist and must not be inside SOURCE: the
#       live data is never written. Swapping it in (with the service
#       stopped) is the operator's step, see docs/runbook.md.
#       Postgres: the newest dump is copied to /root/restore-<label>-<ts>.sql
#       on the database host; loading it is the operator's step.
#   restore-app-data.sh drill [POINT] [--target TARGET]
#       Restore test, isolated: restores ONE target of a point (default: the
#       newest point, a target chosen in monthly rotation) into scratch space
#       on this machine ($RESTORE_DRILL_ROOT, default
#       /var/tmp/homelab-restore-drill), never onto a service host. Checks
#       that every path in .owners came back with its owner (as root), SQLite
#       integrity, and Postgres dump completeness (dumps are not loaded: there
#       is no isolated database here). Records the result in
#       $NAS_ROOT/backups/homelab/restore-drill.json for backup-metrics.sh.
#       A drill verifies the sampled target only, not every backup.
#
# Exit: 0 ok, 1 verification, restore or drill failed, 2 usage error, 75 a
# backup run holds the lock (verify/restore/drill wait for no one).
#
# Environment: NAS_ROOT, HOMELAB_INVENTORY_DIR, BACKUP_STATE_DIR as in backup-app-data.sh.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
SNAP_ROOT="$NAS_ROOT/backups/homelab/snapshots"
STATE_DIR="${BACKUP_STATE_DIR:-$HOME/.local/state/homelab-backup}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() { sed -n '6,46p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "restore-app-data: $*" >&2; exit 2; }

points() {
  find "$SNAP_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -regex '.*/[0-9-]+T[0-9]+\(-[0-9]+\)?' -printf '%f\n' 2>/dev/null | sort
}
resolve_point() { # name|latest|"" -> name
  local p="${1:-latest}"
  [ "$p" = latest ] && p="$(points | tail -1)"
  [ -n "$p" ] || die "no recovery points under $SNAP_ROOT"
  [[ "$p" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}(-[0-9]+)?$ ]] || die "not a recovery point name: $p"
  [ -f "$SNAP_ROOT/$p/SNAPSHOT.json" ] || die "no recovery point $p (or it has no SNAPSHOT.json)"
  echo "$p"
}
# Refuse while a backup run holds the lock: it may be pruning this point.
no_backup_running() {
  local lock="$STATE_DIR/backup-app-data.lock"
  [ -e "$lock" ] || return 0
  exec 8<"$lock"
  flock -n 8 || { echo "restore-app-data: a backup run is in progress; try later" >&2; exit 75; }
}
dir_slug() { echo "$1" | sed -e 's#^/##' -e 's#/#_#g'; }

cmd_list() {
  local p
  for p in $(points); do
    python3 - "$SNAP_ROOT/$p/SNAPSHOT.json" "$p" <<'PY'
import collections, json, sys
try:
    t = json.load(open(sys.argv[1]))["targets"]
except Exception as e:
    print(f"{sys.argv[2]}  unreadable SNAPSHOT.json ({e})"); sys.exit(0)
c = collections.Counter(v["copy"] for v in t.values())
print(f"{sys.argv[2]}  {len(t)} targets: " + ", ".join(f"{n} {k}" for k, n in sorted(c.items())))
PY
  done
}

cmd_verify() {
  local p; p="$(resolve_point "${1:-}")"
  no_backup_running
  python3 "$REPO_DIR/scripts/restore_checks.py" verify "$SNAP_ROOT/$p"
}

# host_for TARGET -> "user@ip jump" from the backup plan (scripts/backup_plan.py)
host_for() {
  local kind="${1%%:*}" label="${1#*:}" lines line
  case "$kind" in
    guest)
      lines="$(python3 "$REPO_DIR/scripts/backup_plan.py" guests)" || die "cannot read the backup plan"
      line="$(awk -F'\t' -v l="$label" '$1 == l {print "root@" $2, $4}' <<< "$lines")" ;;
    postgres)
      lines="$(python3 "$REPO_DIR/scripts/backup_plan.py" postgres)" || die "cannot read the backup plan"
      line="$(awk -F'\t' -v l="$label" '$1 == l {print "root@" $2, "-"}' <<< "$lines")" ;;
    standalone)
      lines="$(python3 "$REPO_DIR/scripts/backup_plan.py" standalone)" || die "cannot read the backup plan"
      line="$(awk -F'\t' -v l="$label" '$1 == l {print $3 "@" $2, $5}' <<< "$lines")" ;;
    *) die "cannot restore $kind targets with this tool (k3s: copy the PVC dir back by hand)" ;;
  esac
  [ -n "$line" ] || die "no host for $1 in the inventory's backup plan"
  echo "$line"
}
ssh_to() { # target jump cmd
  if [ "$2" != "-" ]; then ssh "${SSH_OPTS[@]}" -J "$2" "$1" "$3"; else ssh "${SSH_OPTS[@]}" "$1" "$3"; fi
}

cmd_restore() {
  local point="" target="" source="" to="" apply=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=true ;;
      --to) [ $# -ge 2 ] || die "--to needs a path"; to="$2"; shift ;;
      -*) die "unknown option: $1" ;;
      *) if [ -z "$point" ]; then point="$1"
         elif [ -z "$target" ]; then target="$1"
         elif [ -z "$source" ]; then source="$1"
         else die "unexpected argument: $1"; fi ;;
    esac
    shift
  done
  [ -n "$point" ] && [ -n "$target" ] || die "usage: restore POINT TARGET [SOURCE] [--to PATH] [--apply]"
  point="$(resolve_point "$point")"
  local dir copy
  read -r dir copy < <(python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))["targets"].get(sys.argv[2]); print(t["dir"], t["copy"]) if t else print("- -")' \
    "$SNAP_ROOT/$point/SNAPSHOT.json" "$target")
  [ "$dir" != "-" ] || die "$target is not in recovery point $point"
  [ "$copy" != missing ] || { echo "restore-app-data: $target has no good copy in $point" >&2; exit 1; }
  local host jump ts
  read -r host jump < <(host_for "$target")
  ts="$(date '+%Y%m%d-%H%M%S')"

  if [[ "$target" == postgres:* ]]; then
    local dump
    dump="$(find "$SNAP_ROOT/$point/$dir" -maxdepth 1 -name '*.sql' ! -name 'all_*' -printf '%f\n' | sort | tail -1)"
    [ -n "$dump" ] || { echo "restore-app-data: no dump for $target in $point" >&2; exit 1; }
    to="${to:-/root/restore-${target#postgres:}-$ts.sql}"
    echo "plan: copy $point/$dir/$dump -> $host:$to"
    echo "then load it yourself (cluster dumps: psql -U <superuser> -f; db-* dumps: psql -U <owner> -d <db> -f)."
    $apply || { echo "(plan only; add --apply)"; return 0; }
    no_backup_running
    ssh_to "$host" "$jump" "test ! -e '$to'" || { echo "restore-app-data: $to already exists on $host" >&2; exit 1; }
    rsync -a -e "ssh ${SSH_OPTS[*]}$([ "$jump" != "-" ] && echo " -J $jump")" \
      "$SNAP_ROOT/$point/$dir/$dump" "$host:$to"
    echo "copied to $host:$to"
    return 0
  fi

  [ -n "$source" ] || die "files restore needs SOURCE (/path, volume:NAME or sqlite:/path)"
  local src live kind=dir
  case "$source" in
    volume:*)
      [[ "${source#volume:}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "bad volume name: ${source#volume:}"
      src="$SNAP_ROOT/$point/$dir/volumes/${source#volume:}"
      live="/var/lib/docker/volumes/${source#volume:}/_data" ;;
    sqlite:/*)
      kind=sqlite
      src="$SNAP_ROOT/$point/$dir/sqlite_$(dir_slug "${source#sqlite:}")/$(basename "${source#sqlite:}")"
      live="${source#sqlite:}" ;;
    /*)
      src="$SNAP_ROOT/$point/$dir/$(dir_slug "$source")"
      live="$source" ;;
    *) die "SOURCE must be /path, volume:NAME or sqlite:/path" ;;
  esac
  if [ "$kind" = sqlite ]; then [ -f "$src" ] || die "$source is not in $target in $point (looked for $src)"
  else [ -d "$src" ] || die "$source is not in $target in $point (looked for $src)"; fi
  # Ownership is applied on the host as root from this manifest: check it first.
  if [ "$kind" = dir ]; then
    python3 "$REPO_DIR/scripts/restore_checks.py" owners "$src" || exit 1
  fi
  to="${to:-$live.restored-$ts}"
  case "$to" in /*) ;; *) die "--to must be an absolute path" ;; esac
  case "${to%/}/" in
    "${live%/}/"*) die "refusing to restore over or inside the live path $live; restore beside it and swap" ;;
  esac
  echo "plan: copy $point/${src#"$SNAP_ROOT/$point/"} -> $host:$to$([ "$kind" = dir ] && echo ", then apply and check ownership from .owners")"
  $apply || { echo "(plan only; add --apply)"; return 0; }
  no_backup_running
  ssh_to "$host" "$jump" "test ! -e '$to'" || { echo "restore-app-data: $to already exists on $host" >&2; exit 1; }
  local rsh="ssh ${SSH_OPTS[*]}"
  [ "$jump" = "-" ] || rsh+=" -J $jump"
  if [ "$kind" = sqlite ]; then
    rsync -a -e "$rsh" "$src" "$host:$to" || { echo "restore-app-data: copy failed" >&2; exit 1; }
    if ! ssh_to "$host" "$jump" "python3 -c 'import sqlite3,sys; r=sqlite3.connect(sys.argv[1]).execute(\"PRAGMA integrity_check\").fetchone()[0]; sys.exit(0 if r==\"ok\" else \"integrity_check: \"+r)' '$to'"; then
      echo "restore-app-data: $host:$to fails PRAGMA integrity_check" >&2
      exit 1
    fi
    echo "restored to $host:$to (integrity_check ok). Swap it in with the service stopped."
    return 0
  fi
  if ! rsync -aHAX --exclude=/.last-success -e "$rsh" "$src/" "$host:$to/"; then
    echo "restore-app-data: copy failed; partial restore left at $host:$to" >&2
    exit 1
  fi
  # .owners lines are uid|gid|type|relpath; an empty relpath is the top dir.
  # Applied as root (sudo -n for a non-root login), then every path is
  # checked; .owners is removed only when all match (verify-owners).
  if ! ssh_to "$host" "$jump" "cd '$to' && if [ \"\$(id -u)\" = 0 ]; then as=; else as='sudo -n'; fi && while IFS='|' read -r u g t p; do \$as chown -h \"\$u:\$g\" \"./\${p:-.}\" || exit 1; done < .owners && bad=0 && while IFS='|' read -r u g t p; do [ \"\$(stat -c %u:%g \"./\${p:-.}\")\" = \"\$u:\$g\" ] || bad=\$((bad + 1)); done < .owners && [ \$bad -eq 0 ] || { echo \"verify-owners: \$bad path(s) with the wrong owner\" >&2; exit 1; }; rm -f .owners"; then
    echo "restore-app-data: ownership could not be applied or checked at $host:$to (.owners kept there)" >&2
    exit 1
  fi
  echo "restored to $host:$to (ownership applied and checked). Swap it in with the service stopped."
}

# Isolated restore test of one target; see the header. Nothing here talks to
# a service host: the copy goes from the backup tree to local scratch space.
cmd_drill() {
  local point="" target=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --target) [ $# -ge 2 ] || die "--target needs a name"; target="$2"; shift ;;
      -*) die "unknown option: $1" ;;
      *) [ -z "$point" ] || die "unexpected argument: $1"; point="$1" ;;
    esac
    shift
  done
  point="$(resolve_point "${point:-latest}")"
  no_backup_running
  local root="${RESTORE_DRILL_ROOT:-/var/tmp/homelab-restore-drill}" work rc=0
  mkdir -p "$root" && chmod 700 "$root" || die "cannot create $root"
  work="$(mktemp -d "$root/run.XXXXXX")"
  python3 "$REPO_DIR/scripts/restore_checks.py" drill "$SNAP_ROOT" "$point" "$target" "$work" \
    "$NAS_ROOT/backups/homelab/restore-drill.json" || rc=$?
  rm -rf -- "$work"
  return "$rc"
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  verify) shift; [ $# -le 1 ] || die "usage: verify [POINT]"; cmd_verify "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  drill) shift; cmd_drill "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
