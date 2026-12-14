#!/usr/bin/env bash
# Install code that root runs as an immutable release, then switch to it.
# Sourced by scripts/deploy-burndev-jobs.sh (on burndev) and sent, with a
# short driver, to the runner LXC by scripts/deploy-backup-runner.sh.
#
#   <root>/releases/<sha>/   one commit's files, owned by <owner>, nothing
#                            group- or world-writable; never changed again
#   <root>/current           symlink to the release jobs run
#   <root>/previous          the sha `current` pointed to before (rollback)
#
# A job that resolves `current` once at start (cd <root>/current && cd
# "$(pwd -P)") keeps running its own release when `current` moves.

# release_unsafe_parents PATH OWNER: print PATH and each parent up to / that
# someone other than root or OWNER could change.
release_unsafe_parents() {
  local p="$1" owner="$2" o m
  while :; do
    if [ -e "$p" ]; then
      o="$(stat -c %U "$p")"; m="$(stat -c %a "$p")"
      if [ "$o" != root ] && [ "$o" != "$owner" ]; then
        echo "$p (owner $o)"
      elif (( 8#$m & 8#022 )) && [ ! -k "$p" ]; then
        # Writable by group/others. A sticky directory (/tmp) is fine: others
        # cannot rename or delete the entries we own inside it.
        echo "$p (mode $m)"
      fi
    fi
    [ "$p" = / ] && break
    p="$(dirname "$p")"
  done
}

# release_unsafe_files DIR OWNER: files in DIR not owned by OWNER or writable
# by group/others (symlinks excluded: their mode means nothing).
release_unsafe_files() {
  find "$1" ! -type l \( ! -user "$2" -o -perm /022 \) -printf '%p (%u, %m)\n'
}

# release_install ROOT SHA OWNER KEEP < tar: unpack the tar on stdin as
# ROOT/releases/SHA (unless it exists), check it, switch ROOT/current to it,
# and remove all but the KEEP newest releases (never current or previous).
release_install() {
  local root="$1" sha="$2" owner="$3" keep="$4"
  local rel="$root/releases/$sha" bad tmp old
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: not a commit sha: $sha" >&2; return 2; }

  install -d -m 0755 -o "$owner" "$root" "$root/releases" || return 1
  bad="$(release_unsafe_parents "$root/releases" "$owner")"
  [ -z "$bad" ] || { printf 'ERROR: unsafe parent directories:\n%s\n' "$bad" >&2; return 1; }

  if [ -d "$rel" ]; then
    cat > /dev/null   # already unpacked: releases never change
  else
    tmp="$(mktemp -d "$root/releases/.incoming.XXXXXX")" || return 1
    if ! tar -x -C "$tmp" --no-same-owner; then
      rm -rf "$tmp"; echo "ERROR: could not unpack release $sha" >&2; return 1
    fi
    echo "$sha" > "$tmp/REVISION"
    chmod -R u+rwX,go+rX,go-w "$tmp" && chmod 0755 "$tmp" && mv -T "$tmp" "$rel" \
      || { rm -rf "$tmp"; echo "ERROR: could not install release $sha" >&2; return 1; }
  fi
  bad="$(release_unsafe_files "$rel" "$owner")"
  [ -z "$bad" ] || { printf 'ERROR: release %s has files root should not trust:\n%s\n' "$rel" "$bad" >&2; return 1; }

  old="$(readlink "$root/current" 2>/dev/null || true)"; old="${old##*/}"
  if [ -n "$old" ] && [ "$old" != "$sha" ]; then
    echo "$old" > "$root/previous"
  fi
  ln -sfn "releases/$sha" "$root/current.new" && mv -T "$root/current.new" "$root/current" || return 1

  local prev r
  prev="$(cat "$root/previous" 2>/dev/null || true)"
  for r in $(ls -1t "$root/releases" | tail -n +"$((keep + 1))"); do
    [ "$r" = "$sha" ] || [ "$r" = "$prev" ] || rm -rf "${root:?}/releases/$r"
  done
  echo "release $sha installed in $root${old:+ (previous: $old)}"
}
