#!/usr/bin/env bash
# Compare the LXC 115 backup runner code and cron entry against the repository.
# Exit 0 if no drift, 1 if differences are found, 2 if the runner could not
# be checked (unreachable, command failed): the result is then incomplete.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
# The runner LXC, its Proxmox node and the cron schedule: backup.runner and
# backup.schedule in inventory/backup.yml, through the planner.
runner="$(python3 "$REPO_DIR/scripts/backup_plan.py" runner)" || exit 2
IFS=$'\t' read -r LXC_ID PVE_HOST _ SCHEDULE <<< "$runner"
[ -n "${LXC_ID:-}" ] && [ -n "${PVE_HOST:-}" ] || { echo "cannot resolve the backup runner" >&2; exit 2; }
TARGET_DIR="/opt/homelab/current"   # the release cron runs (deploy-backup-runner.sh)
DRIFT=0
ERROR=0


lxc_run() {
  local cmd="$1" b64
  b64="$(printf '%s' "$cmd" | base64 -w0)"
  ssh -o ConnectTimeout=5 "root@$PVE_HOST" "pct exec $LXC_ID -- bash -c 'echo $b64 | base64 -d | bash'"
}

# Compared with the committed HEAD: deploy-backup-runner.sh ships commits,
# never the working tree.
HEAD_SHA="$(git rev-parse HEAD)"

echo "== Checking LXC $LXC_ID backup runner =="

if ! deployed="$(lxc_run "cat \${ROOT:-}$TARGET_DIR/REVISION")"; then
  echo "ERROR: cannot read the deployed revision on LXC $LXC_ID"
  ERROR=1
elif [ "$deployed" != "$HEAD_SHA" ]; then
  echo "DRIFT: LXC $LXC_ID runs $deployed, HEAD is $HEAD_SHA"
  DRIFT=1
else
  echo "OK: LXC $LXC_ID runs HEAD ($HEAD_SHA)"
fi

# Every shipped file against a checksum list made here from HEAD, the trusted
# side: one listing from the runner instead of a round trip per file. Files the
# runner has beyond these are not reported.
HEAD_TREE="$(mktemp -d)"
trap 'rm -rf "$HEAD_TREE"' EXIT
SHIPPED=(scripts inventory/hosts.yml inventory/backup.yml)   # as deploy-backup-runner.sh ships them
git archive --format=tar HEAD -- "${SHIPPED[@]}" | tar -x -C "$HEAD_TREE"
mapfile -t files < <(git ls-tree -r --name-only HEAD -- "${SHIPPED[@]}")
expected="$(cd "$HEAD_TREE" && sha256sum -- "${files[@]}")"
# ROOT is unset on the runner; tests point it at a sandbox tree.
if ! actual="$(lxc_run "command -v sha256sum >/dev/null || exit 3; cd \${ROOT:-}$TARGET_DIR 2>/dev/null || exit 0; sha256sum -- ${files[*]@Q} 2>/dev/null; true")"; then
  echo "ERROR: cannot checksum the release on LXC $LXC_ID"
  ERROR=1
else
  declare -A have=()
  while read -r sum rel; do [ -z "$rel" ] || have["$rel"]="$sum"; done <<< "$actual"
  bad=0
  while read -r sum rel; do
    if [ -z "${have[$rel]:-}" ]; then
      echo "DRIFT: $rel missing or unreadable on LXC $LXC_ID ($TARGET_DIR/$rel)"
      bad=1
    elif [ "${have[$rel]}" != "$sum" ]; then
      echo "DRIFT: $rel differs on LXC $LXC_ID"
      bad=1
    fi
  done <<< "$expected"
  if [ "$bad" -eq 0 ]; then
    echo "OK: ${#files[@]} files on LXC $LXC_ID match HEAD"
  else
    DRIFT=1
  fi
fi

# Cron must use the local copy at the configured schedule and must not use the
# NAS mirror.
if ! cron="$(lxc_run "crontab -l 2>/dev/null || true")"; then
  echo "ERROR: cannot read the crontab on LXC $LXC_ID"
  ERROR=1
else
  expected="$SCHEDULE cd $TARGET_DIR && cd \"\$(pwd -P)\" && bash scripts/backup-app-data.sh"
  if printf '%s\n' "$cron" | grep -Fq "$expected"; then
    echo "OK: cron uses $expected"
  else
    echo "DRIFT: cron does not use: $expected"
    DRIFT=1
  fi
  # The monthly isolated restore drill (deploy-backup-runner.sh installs it).
  drill="30 5 3 * * cd $TARGET_DIR && cd \"\$(pwd -P)\" && bash scripts/restore-app-data.sh drill"
  if printf '%s\n' "$cron" | grep -Fq "$drill"; then
    echo "OK: cron runs the restore drill"
  else
    echo "DRIFT: cron does not run: $drill"
    DRIFT=1
  fi
  if printf '%s\n' "$cron" | grep -q "/mnt/synology/homelab/repo/scripts/backup-app-data.sh"; then
    echo "DRIFT: cron still uses the NAS mirror script"
    DRIFT=1
  fi
fi

# Root runs this code: nothing in the release may be writable by anyone else.
if ! unsafe="$(lxc_run "find \${ROOT:-}$TARGET_DIR/ ! -type l \( ! -user \${JOBS_OWNER:-root} -o -perm /022 \) -print")"; then
  echo "ERROR: cannot check file ownership on LXC $LXC_ID"
  ERROR=1
elif [ -n "$unsafe" ]; then
  echo "DRIFT: files root runs are writable by others on LXC $LXC_ID:"
  printf '  %s\n' $unsafe
  DRIFT=1
else
  echo "OK: release owned by root, not writable by others"
fi

# The runner must be able to read its backup plan from the shipped inventory.
rc=0
# (A release from before the planner has none: that is drift, not an error.)
lxc_run "cd \${ROOT:-}$TARGET_DIR && { [ -f scripts/backup_plan.py ] || exit 1; } && python3 scripts/backup_plan.py check" || rc=$?
if [ "$rc" -eq 0 ]; then
  echo "OK: the runner reads its backup plan"
elif [ "$rc" -ne 1 ]; then
  echo "ERROR: cannot run the backup plan check on LXC $LXC_ID (exit $rc)"
  ERROR=1
else
  echo "DRIFT: the runner cannot read its backup plan from its inventory"
  DRIFT=1
fi

if [ "$ERROR" -eq 1 ]; then
  echo "Check incomplete: see ERROR lines (exit 2, drift unknown)."
  exit 2
fi
if [ "$DRIFT" -eq 0 ]; then
  echo "No drift detected for LXC $LXC_ID backup runner."
else
  echo "Drift detected. Run: bash scripts/deploy-backup-runner.sh"
  exit 1
fi
