#!/usr/bin/env bash
# Nightly detection: run every drift and freshness check, and export one
# Prometheus metric per check for node-exporter's textfile collector on
# burndev. Changes nothing anywhere (all checks are read-only).
#
#   homelab_check_success{check="..."}        1 ok, 0 failed
#   homelab_check_exit_code{check="..."}      0 ok, 1 drift/failed, 2+ could
#                                             not check (error, result unknown)
#   homelab_check_duration_seconds{check="..."}
#   homelab_containers_unhealthy{host="..."}  unhealthy containers per Docker host
#   homelab_containers_check_ok{host="..."}   0 if that host could not be asked
#   homelab_health_last_run_timestamp
#
# Runs from npburney's crontab on burndev (iac/backup/burndev-user.cron).
# The metrics file must exist and be writable by npburney (created once as
# root, see docs/runbook.md). Logs per check go to $STATE/health/<check>.log.
#
# Usage: bash scripts/homelab-health-check.sh [check ...]   (default: all)
# A run of only some checks prints results but does not publish metrics (it
# would replace the full set with a partial one); PUBLISH=1 forces it.
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1
STATE="${STATE:-$HOME/.local/state/homelab}"
PROM_FILE="${PROM_FILE:-/var/lib/node-exporter/textfile_collector/homelab_health.prom}"
# Home Assistant writes its own daily automatic backups to this NAS share
# (HA backup location "synology", CIFS). This only checks they are fresh.
HA_BACKUP_DIR="${HA_BACKUP_DIR:-/mnt/syn/backups/services/homeassistant}"
HA_MAX_AGE_H="${HA_MAX_AGE_H:-36}"
LOGDIR="$STATE/health"
ANSIBLE="${HEALTH_ANSIBLE:-.venv/bin/ansible}"   # relative to iac/ansible; tests override

export ANSIBLE_NOCOLOR=1 HOMELAB_INVENTORY_LIVE=1
# cron's PATH is /usr/bin:/bin; kubectl lives in /usr/local/bin on burndev,
# so the k8s, inventory and validate checks failed with "kubectl not found"
# every night until 2026-12-14. Appended, so an earlier PATH entry still wins.
export PATH="$PATH:${HEALTH_EXTRA_PATH:-/usr/local/bin}"

ALL=(stacks caddy k8s backup-runner backup-freshness ha-backup inventory syslog storage validate)
if [ "${1:-}" = --status ]; then
  [ -r "$PROM_FILE" ] || { echo "No nightly results at $PROM_FILE. Run on burndev."; exit 2; }
  awk -F '[ "]+' -v expected="${#ALL[@]}" -v dir="$LOGDIR" -v now="$(date +%s)" '
    /^homelab_check_exit_code/ {
      checks++
      if ($4 != 0) { issues++; print ($4 == 1 ? "FAILED" : "ERROR"), $2, dir "/" $2 ".log" }
    }
    /^homelab_containers_check_ok/ { hosts++; if (!$4) { issues++; print "UNREACHABLE", $2 } }
    /^homelab_containers_unhealthy/ && $4 > 0 { issues++; print "UNHEALTHY", $2, $4, "containers" }
    /^homelab_health_last_run_timestamp/ { stamp=$2 }
    END {
      if (!stamp || !hosts || checks != expected) { print "Incomplete nightly results"; exit 2 }
      print "Last scan:", strftime("%F %T", stamp), "-", checks, "checks,", hosts, "Docker hosts"
      if (now - stamp > 36*3600) { print "STALE: check the 05:30 cron job"; exit 2 }
      if (issues) exit 1
      print "No issues reported"
    }' "$PROM_FILE"
  exit $?
fi

CHECKS=("${ALL[@]}")
if (( $# )); then
  CHECKS=("$@")
  for c in "$@"; do
    if [[ " ${ALL[*]} " != *" $c "* || $c == *" "* ]]; then
      echo "Choose from: ${ALL[*]}" >&2
      exit 2
    fi
  done
fi
mkdir -p "$LOGDIR" || exit 2
metrics=()

check_stacks() {
  # A failed play means some hosts were not checked: error, not drift.
  make -s stacks-check HOST= || return 2
  # Any "changed" in check mode means live differs from the repo.
  ! grep -qE 'changed=[1-9]' "$LOGDIR/stacks.log"
}
check_caddy()            { bash scripts/check-caddy-drift.sh; }
check_k8s()              { bash scripts/check-k8s-drift.sh; }
check_backup-runner()    { bash scripts/check-backup-runner-drift.sh; }
check_backup-freshness() { python3 scripts/check-backup-freshness.py; }
check_syslog()           { python3 scripts/check-syslog-coverage.py; }
check_storage()          { bash scripts/check-storage.sh; }
check_validate()         { make -s validate; }
check_ha-backup() {
  local newest
  newest=$(find "$HA_BACKUP_DIR" -maxdepth 1 -name '*.tar' -mmin "-$((HA_MAX_AGE_H * 60))" | head -1)
  [ -n "$newest" ] || { echo "no Home Assistant backup newer than ${HA_MAX_AGE_H}h in $HA_BACKUP_DIR"; return 1; }
  echo "newest: $newest"
}
check_inventory() {
  bash scripts/audit/collect.sh "$STATE/audit/raw" || return 2
  echo "Report: $STATE/audit/drift.md"
  python3 scripts/audit/compare.py "$STATE/audit/raw" > "$STATE/audit/drift.md"   # 0/1/2
}

# One line per Docker host: "host N" (unhealthy count) or "host -" (could not
# ask it; before, such a host silently dropped out of the metrics). On VM 125
# Ansible is not root and Docker needs sudo.
unhealthy_containers() {
  (cd iac/ansible && timeout 600 "$ANSIBLE" stack_hosts -o -m ansible.builtin.shell \
      -a 'f="ps -q --filter health=unhealthy"; ids=$(docker $f 2>/dev/null || sudo -n docker $f) || exit 1; echo "$ids" | wc -w') 2>/dev/null \
    | sed -nE -e 's/^([^ |]+) \| CHANGED.*\(stdout\) *([0-9]+).*/\1 \2/p' \
              -e 's/^([^ |]+) \| (UNREACHABLE|FAILED).*/\1 -/p'
}

result=0
for c in "${CHECKS[@]}"; do
  start=$(date +%s)
  rc=0; "check_$c" > "$LOGDIR/$c.log" 2>&1 || rc=$?
  ok=$([ "$rc" -eq 0 ] && echo 1 || echo 0)
  dur=$(( $(date +%s) - start ))
  echo "$(date -Is) $c ok=$ok rc=$rc ${dur}s"
  if (( rc )); then
    echo "  See $LOGDIR/$c.log"
    if [[ $c == inventory && $rc == 1 ]]; then echo "  Report: $STATE/audit/drift.md"; fi
    if (( rc > result )); then result=$rc; fi
  fi
  metrics+=("homelab_check_success{check=\"$c\"} $ok"
            "homelab_check_exit_code{check=\"$c\"} $rc"
            "homelab_check_duration_seconds{check=\"$c\"} $dur")
done

if [ "${CHECKS[*]}" != "${ALL[*]}" ] && [ "${PUBLISH:-0}" != 1 ]; then
  echo "partial run (${CHECKS[*]}): metrics not published (PUBLISH=1 forces it)"
  exit "$result"
fi

while read -r host n; do
  if [ "$n" = - ]; then
    echo "$(date -Is) containers: could not ask $host"
    metrics+=("homelab_containers_check_ok{host=\"$host\"} 0")
  else
    metrics+=("homelab_containers_unhealthy{host=\"$host\"} $n"
              "homelab_containers_check_ok{host=\"$host\"} 1")
  fi
done < <(unhealthy_containers)


{
  echo "# HELP homelab_check_success Nightly homelab check result (1 ok, 0 failed)."
  echo "# TYPE homelab_check_success gauge"
  echo "# HELP homelab_check_exit_code Check exit status (0 ok, 1 drift or failed, 2+ could not check)."
  echo "# TYPE homelab_check_exit_code gauge"
  echo "# HELP homelab_check_duration_seconds Check run time."
  echo "# TYPE homelab_check_duration_seconds gauge"
  echo "# HELP homelab_containers_unhealthy Containers reporting unhealthy, per Docker host."
  echo "# TYPE homelab_containers_unhealthy gauge"
  echo "# HELP homelab_containers_check_ok 1 if the host answered the unhealthy-container query."
  echo "# TYPE homelab_containers_check_ok gauge"
  echo "# HELP homelab_health_last_run_timestamp Unix time of the last full run."
  echo "# TYPE homelab_health_last_run_timestamp gauge"
  printf '%s\n' "${metrics[@]}"
  echo "homelab_health_last_run_timestamp $(date +%s)"
} > "$STATE/homelab_health.prom.tmp"
# Atomic when we may create files in the textfile directory (rename within
# it); otherwise, as installed today (root-owned directory, our own file),
# overwrite in place: one small write, but a scrape can still catch it empty.
dir="$(dirname "$PROM_FILE")"
if [ -w "$dir" ]; then
  cp "$STATE/homelab_health.prom.tmp" "$dir/.homelab_health.prom.$$" \
    && chmod 644 "$dir/.homelab_health.prom.$$" \
    && mv -f "$dir/.homelab_health.prom.$$" "$PROM_FILE"
elif [ -w "$PROM_FILE" ]; then
  cat "$STATE/homelab_health.prom.tmp" > "$PROM_FILE"
else
  echo "WARN: $PROM_FILE not writable; metrics left in $STATE/homelab_health.prom.tmp" >&2
  exit 1
fi
