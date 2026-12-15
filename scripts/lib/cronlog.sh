#!/usr/bin/env bash
# Run a cron job with its output kept and bounded, instead of >/dev/null.
#   bash scripts/lib/cronlog.sh [-q] LOG command [args...]
# Appends "== <time> start: command", the output, and "== <time> exit N" to
# LOG, then exits with the command's status. -q (for frequent jobs): log a
# run only if it printed something or failed. LOG rotates first when it is
# over CRONLOG_MAX_BYTES (1 MiB) to LOG.1 .. LOG.CRONLOG_KEEP (4).
set -uo pipefail
quiet=0
[ "${1:-}" = -q ] && { quiet=1; shift; }
[ $# -ge 2 ] || { echo "usage: cronlog.sh [-q] LOG command [args...]" >&2; exit 2; }
log="$1"; shift
max="${CRONLOG_MAX_BYTES:-1048576}" keep="${CRONLOG_KEEP:-4}"

mkdir -p "$(dirname "$log")"
if [ -f "$log" ] && [ "$(stat -c %s "$log")" -gt "$max" ]; then
  for ((i = keep - 1; i >= 1; i--)); do
    [ -f "$log.$i" ] && mv -f "$log.$i" "$log.$((i + 1))"
  done
  mv -f "$log" "$log.1"
fi

out="$(mktemp)"
trap 'rm -f "$out"' EXIT
start="$(date -Is)"
rc=0
"$@" > "$out" 2>&1 || rc=$?
if [ "$quiet" -eq 0 ] || [ "$rc" -ne 0 ] || [ -s "$out" ]; then
  { echo "== $start start: $*"; cat "$out"; echo "== $(date -Is) exit $rc"; } >> "$log"
fi
exit "$rc"
