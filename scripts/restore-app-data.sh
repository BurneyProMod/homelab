#!/usr/bin/env bash
set -euo pipefail

# Inspect, verify and restore app-data recovery points written by
# backup-app-data.sh ($NAS_ROOT/backups/homelab/snapshots/<point>/).
#
#   restore-app-data.sh list
#   restore-app-data.sh verify [POINT]
#       Read-only integrity check of a point (default: newest). Fails when a
#       target is missing, a copied directory has no .owners manifest or a
#       path listed in it is absent, or a Postgres dump lacks pg_dump's
#       completion marker.
#   restore-app-data.sh restore POINT TARGET [SOURCE] [--to PATH] [--apply]
#       TARGET is a name from SNAPSHOT.json (guest:LABEL, standalone:LABEL,
#       postgres:LABEL). Without --apply only the plan is printed.
#       Files: SOURCE (the original path, e.g. /etc/caddy) is copied to
#       SOURCE.restored-<ts> on its host (or --to PATH), then ownership from
#       the .owners manifest is applied there as root. The live path is never
#       written: swapping it in (with the service stopped) is the operator's
#       step, see docs/runbook.md.
#       Postgres: the newest dump is copied to /root/restore-<label>-<ts>.sql
#       on the database host; loading it is the operator's step.
#
# Exit: 0 ok, 1 verification or restore failed, 2 usage error, 75 a backup
# run holds the lock (verify/restore wait for no one).
#
# Environment: NAS_ROOT, HOSTS_YAML, BACKUP_STATE_DIR as in backup-app-data.sh.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/scripts/lib-paths.sh"
source "$REPO_DIR/scripts/lib-config.sh"
SNAP_ROOT="$NAS_ROOT/backups/homelab/snapshots"
STATE_DIR="${BACKUP_STATE_DIR:-$HOME/.local/state/homelab-backup}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() { sed -n '6,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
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
  python3 - "$SNAP_ROOT/$p" <<'PY'
import json, os, sys
root = sys.argv[1]
meta = json.load(open(os.path.join(root, "SNAPSHOT.json")))
problems, checked = [], 0
for name, t in sorted(meta["targets"].items()):
    if t["copy"] == "missing":
        problems.append(f"{name}: no good copy in this point")
        continue
    d = os.path.join(root, t["dir"])
    if not os.path.isdir(d):
        problems.append(f"{name}: {t['dir']} is absent")
        continue
    if name.startswith("postgres:"):
        dumps = sorted(f for f in os.listdir(d) if f.endswith(".sql") and not f.startswith("all_"))
        if not dumps:
            problems.append(f"{name}: no dump")
            continue
        newest = os.path.join(d, dumps[-1])
        with open(newest, "rb") as f:
            f.seek(max(0, os.path.getsize(newest) - 4096))
            tail = f.read()
        if b"dump complete" not in tail:
            problems.append(f"{name}: {dumps[-1]} has no completion marker")
        checked += 1
        continue
    # Data dirs: <dir>/<slug>/ and <dir>/volumes/<name>/ carry .owners
    # manifests (sqlite_* snapshots do not).
    subdirs = [os.path.join(d, s) for s in os.listdir(d)
               if os.path.isdir(os.path.join(d, s)) and s not in ("volumes",) and not s.startswith("sqlite_")]
    if os.path.isdir(os.path.join(d, "volumes")):
        subdirs += [os.path.join(d, "volumes", v) for v in os.listdir(os.path.join(d, "volumes"))]
    if name.startswith("k3s:"):
        subdirs = [d]
    for sd in subdirs:
        owners = os.path.join(sd, ".owners")
        rel = os.path.relpath(sd, root)
        if not os.path.isfile(owners):
            problems.append(f"{name}: {rel} has no .owners manifest")
            continue
        missing = 0
        with open(owners, errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("|", 3)
                if len(parts) == 4 and parts[3] and not os.path.lexists(os.path.join(sd, parts[3])):
                    missing += 1
        if missing:
            problems.append(f"{name}: {rel}: {missing} path(s) in .owners are absent")
        checked += 1
for p in problems:
    print(f"PROBLEM {p}")
print(f"{os.path.basename(root)}: {checked} checked, {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
PY
}

# host_for TARGET -> "user@ip jump" from config/hosts.yaml
host_for() {
  local kind="${1%%:*}" label="${1#*:}" line
  case "$kind" in
    guest|postgres)
      line="$(cfg_guests_backup | awk -v l="$label" '$1 == l {print "root@" $2, $4}')" ;;
    standalone)
      line="$(cfg_standalone_backup | awk -v l="$label" '$1 == l {print $3 "@" $2, $5}')" ;;
    *) die "cannot restore $kind targets with this tool (k3s: copy the PVC dir back by hand)" ;;
  esac
  [ -n "$line" ] || die "no host for $1 in $HOSTS_YAML"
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

  [ -n "$source" ] || die "files restore needs SOURCE (the original path)"
  case "$source" in /*) ;; *) die "SOURCE must be an absolute path" ;; esac
  local src
  src="$SNAP_ROOT/$point/$dir/$(dir_slug "$source")"
  [ -d "$src" ] || die "$source is not in $target in $point (looked for $src)"
  to="${to:-$source.restored-$ts}"
  [ "${to%/}" != "${source%/}" ] || die "refusing to restore over the live path $source; restore beside it and swap"
  echo "plan: copy $point/$dir/$(dir_slug "$source") -> $host:$to, then apply ownership from .owners"
  $apply || { echo "(plan only; add --apply)"; return 0; }
  no_backup_running
  ssh_to "$host" "$jump" "test ! -e '$to'" || { echo "restore-app-data: $to already exists on $host" >&2; exit 1; }
  if ! rsync -aHAX --exclude=/.last-success \
      -e "ssh ${SSH_OPTS[*]}$([ "$jump" != "-" ] && echo " -J $jump")" "$src/" "$host:$to/"; then
    echo "restore-app-data: copy failed; partial restore left at $host:$to" >&2
    exit 1
  fi
  # .owners lines are uid|gid|type|relpath; an empty relpath is the top dir.
  if ! ssh_to "$host" "$jump" "cd '$to' && while IFS='|' read -r u g t p; do chown -h \"\$u:\$g\" \"./\${p:-.}\" || exit 1; done < .owners && rm -f .owners"; then
    echo "restore-app-data: ownership could not be applied at $host:$to" >&2
    exit 1
  fi
  echo "restored to $host:$to (ownership applied). Swap it in with the service stopped."
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  verify) shift; [ $# -le 1 ] || die "usage: verify [POINT]"; cmd_verify "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
