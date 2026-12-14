#!/usr/bin/env bash
# Install the code burndev's root cron jobs run, from a committed revision,
# into a root-owned directory the npburney account cannot write.
#
# Why: root cron used to run scripts straight from ~/dev/homelab. Anything that
# could write there (a branch checkout, an editor, a compromised user session,
# a yaml.py beside a `python3 -` heredoc) ran as root. Now:
#
#   /opt/homelab/releases/<sha>/   immutable copy of scripts/ inventory/ config/
#                                  and iac/backup/ at one commit, root:root,
#                                  nothing group- or world-writable
#   /opt/homelab/current           symlink to the release the jobs run
#   /etc/cron.d/homelab-*          installed from the release, not the checkout
#
# A job resolves `current` once when it starts, so switching releases never
# mixes two versions inside one run, and the old release stays on disk.
#
# Usage (from the checkout on burndev):
#   bash scripts/deploy-burndev-jobs.sh --check           installed vs. HEAD; exit 0/1/2
#   bash scripts/deploy-burndev-jobs.sh                   plan: what --apply would do
#   sudo bash scripts/deploy-burndev-jobs.sh --apply [--rev REV]
#
# Only committed content is installed (git archive), never uncommitted edits.
# Rollback: sudo bash scripts/deploy-burndev-jobs.sh --apply --rev <previous sha>
# (the previous sha is printed by --apply and kept in /opt/homelab/previous).
#
# Exit codes: 0 done / in sync, 1 drift (--check) or failed, 2 could not run.
set -euo pipefail

JOBS_ROOT="${JOBS_ROOT:-/opt/homelab}"
CRON_DIR="${CRON_DIR:-/etc/cron.d}"
JOBS_OWNER="${JOBS_OWNER:-root}"   # tests run unprivileged and set their own uid
KEEP_RELEASES="${KEEP_RELEASES:-5}"
LOCK_FILE="${JOBS_LOCK_FILE:-/run/lock/homelab-burndev-jobs.lock}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# What the jobs need, and the cron files to install (repo file -> cron.d name).
CONTENT=(scripts inventory config iac/backup)
CRON_FILES=("iac/backup/backup-metrics.cron:homelab-backup-metrics"
            "iac/backup/burndev-config.cron:homelab-burndev-config")

mode=plan rev=HEAD
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) mode=apply ;;
    --check) mode=check ;;
    --rev) rev="${2:?--rev needs a revision}"; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

die() { echo "ERROR: $*" >&2; exit "${2:-1}"; }

sha="$(git -C "$REPO_DIR" rev-parse --verify -q "$rev^{commit}")" || die "not a commit: $rev" 2
installed="$(readlink "$JOBS_ROOT/current" 2>/dev/null || true)"
installed_sha="${installed##*/}"

# shellcheck source=scripts/lib/release.sh
source "$REPO_DIR/scripts/lib/release.sh"
cron_target() { echo "$CRON_DIR/${1#*:}"; }
cron_source() { echo "${1%%:*}"; }

check() {
  local rc=0
  if [ -z "$installed_sha" ]; then
    echo "not installed: $JOBS_ROOT/current is missing"; return 1
  fi
  [ "$installed_sha" = "$sha" ] || { echo "installed $installed_sha, repo $rev is $sha"; rc=1; }
  local bad
  bad="$(release_unsafe_parents "$JOBS_ROOT/releases/$installed_sha" "$JOBS_OWNER"
         release_unsafe_files "$JOBS_ROOT/releases/$installed_sha" "$JOBS_OWNER" 2>&1)"
  [ -z "$bad" ] || { echo "writable by someone other than $JOBS_OWNER:"; echo "$bad" | sed 's/^/  /'; rc=1; }
  local c
  for c in "${CRON_FILES[@]}"; do
    if ! cmp -s "$JOBS_ROOT/releases/$installed_sha/$(cron_source "$c")" "$(cron_target "$c")"; then
      echo "$(cron_target "$c") differs from the installed release"; rc=1
    fi
  done
  [ "$rc" -ne 0 ] || echo "burndev jobs: release $sha installed, owned by $JOBS_OWNER, cron files match"
  return "$rc"
}

plan() {
  echo "revision:  $rev = $sha"
  echo "installed: ${installed_sha:-none}"
  local c src
  for c in "${CRON_FILES[@]}"; do
    src="$(cron_source "$c")"
    if git -C "$REPO_DIR" show "$sha:$src" | cmp -s - "$(cron_target "$c")"; then
      echo "unchanged: $(cron_target "$c")"
    else
      echo "change:    $(cron_target "$c")"
      git -C "$REPO_DIR" show "$sha:$src" | diff -u "$(cron_target "$c")" - | sed 's/^/  /' || true
    fi
  done
  echo "Run with sudo and --apply to install."
}

apply() {
  [ "$(id -un)" = "$JOBS_OWNER" ] || die "--apply must run as $JOBS_OWNER (sudo)" 2
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "another deploy-burndev-jobs is running ($LOCK_FILE)" 75

  git -C "$REPO_DIR" archive --format=tar "$sha" -- "${CONTENT[@]}" \
    | release_install "$JOBS_ROOT" "$sha" "$JOBS_OWNER" "$KEEP_RELEASES" \
    || die "release not installed; cron files unchanged"

  # Cron files from the release (rename into place: cron never reads half a file).
  local c dst
  for c in "${CRON_FILES[@]}"; do
    dst="$(cron_target "$c")"
    install -m 0644 -o "$JOBS_OWNER" "$JOBS_ROOT/releases/$sha/$(cron_source "$c")" "$dst.new"
    mv -f "$dst.new" "$dst"
  done

  installed_sha="$sha"
  check
}

case "$mode" in
  check) check ;;
  plan) plan ;;
  apply) apply ;;
esac
