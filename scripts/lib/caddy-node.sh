#!/usr/bin/env bash
# Runs INSIDE a Caddy LXC, piped in by scripts/deploy-caddy.sh:
#   pct exec <id> -- bash -s -- ACTION TS
# Candidates are already unpacked in /root/caddy-stage-TS with a MANIFEST of
# "name dest mode" lines. Live files are only touched by `apply`/`rollback`.
#
#   plan      validate candidates, list the live files that would change
#   apply     validate, back up changed live files to /root/caddy-rollback-TS,
#             replace them atomically, activate, health-check; on any failure
#             (a failed install included) restore the backup, verify it
#             (every restored file equals its copy, every new file is gone,
#             node healthy) and exit 1; exit 3 when that cannot be verified.
#             Holds /run/lock/homelab-caddy.lock: one apply per node (exit 75).
#   health    wait until caddy and keepalived are active and the health check passes
#   cleanup   remove the stage directory
#
# ROOT, CADDY_BIN, CADDY_HEALTH_CMD and CADDY_HEALTH_TIMEOUT exist for the
# offline tests; on a node they are unset.

set -euo pipefail
ACTION="${1:?action}"
TS="${2:?timestamp}"
R="${ROOT:-}"
CADDY="${CADDY_BIN:-/usr/local/bin/caddy}"
HEALTH="${CADDY_HEALTH_CMD:-/usr/local/sbin/check_caddy.sh}"
TIMEOUT="${CADDY_HEALTH_TIMEOUT:-30}"
S="$R/root/caddy-stage-$TS"
B="$R/root/caddy-rollback-$TS"

log() { echo "  [$(hostname -s 2>/dev/null || echo lxc)] $*"; }

manifest() { grep -v '^#' "$S/MANIFEST"; }

validate() {
  [ -f "$S/MANIFEST" ] || { log "FAIL: no staged candidates in $S"; return 1; }
  # Capture first: with pipefail, grep -q closing the pipe early fails the pipeline.
  local modules
  modules="$("$CADDY" list-modules 2>/dev/null || true)"
  if ! grep -qFx dns.providers.cloudflare <<< "$modules"; then
    log "FAIL: $CADDY lacks dns.providers.cloudflare"; return 1
  fi
  # Validate the candidate Caddyfile with the candidate environment, in a
  # subshell so its secrets do not leak into anything else.
  if ! ( set -a; . "$S/caddy.env"; set +a
         "$CADDY" validate --adapter caddyfile --config "$S/Caddyfile" ) > "$S/caddy-validate.log" 2>&1; then
    log "FAIL: candidate Caddyfile does not validate:"; tail -n 15 "$S/caddy-validate.log" | sed 's/^/    /'
    return 1
  fi
  if ! keepalived --config-test -f "$S/keepalived.conf" > "$S/keepalived-test.log" 2>&1; then
    log "FAIL: candidate keepalived.conf does not validate:"; tail -n 15 "$S/keepalived-test.log" | sed 's/^/    /'
    return 1
  fi
  if ! systemd-analyze verify "$S/crossroute.service" > "$S/unit-verify.log" 2>&1; then
    log "FAIL: candidate crossroute.service does not verify:"; sed 's/^/    /' "$S/unit-verify.log"
    return 1
  fi
  local f
  for f in check_caddy.sh crossroutes.sh; do
    bash -n "$S/$f" || { log "FAIL: $f has a syntax error"; return 1; }
  done
  log "candidates valid (Caddyfile, keepalived.conf, crossroute.service, scripts)"
}

# Print the manifest names whose live file differs from the candidate.
changed() {
  local name dest mode
  while read -r name dest mode; do
    cmp -s "$S/$name" "$R$dest" || echo "$name"
  done < <(manifest)
}

# Atomic replace that keeps an existing file's owner. Args: name dest mode.
# Called as `if ! install_changed`, where set -e does not apply: every step
# returns explicitly.
install_one() {
  local name="$1" dest="$R$2" mode="$3" tmp
  mkdir -p "$(dirname "$dest")" || return 1
  tmp="$dest.new-$TS"
  cp "$S/$name" "$tmp" || return 1
  if [ -e "$dest" ]; then chown --reference="$dest" "$tmp" || return 1; fi
  chmod "$mode" "$tmp" || return 1
  mv -f "$tmp" "$dest" || return 1
}
install_changed() {
  local name dest mode
  while read -r name dest mode; do
    if has "$name"; then install_one "$name" "$dest" "$mode" || { log "FAIL: cannot install $dest"; return 1; }; fi
  done < <(manifest)
}

has() { grep -qx "$1" "$B/.changed"; }

# Called as `if ! activate`, where set -e does not apply: every step returns
# explicitly.
activate() {
  if has crossroute.service || has envfile.conf; then systemctl daemon-reload || return 1; fi
  # An EnvironmentFile or ExecStart change needs a restart; a Caddyfile
  # change only needs a reload (which fails if caddy rejects the config).
  if has caddy.env || has envfile.conf; then
    systemctl restart caddy || return 1
  elif has Caddyfile; then
    systemctl reload caddy || return 1
  fi
  if has keepalived.conf; then systemctl reload keepalived || return 1; fi
  if has crossroute.service || has crossroutes.sh; then
    systemctl enable crossroute || return 1
    systemctl restart crossroute || return 1
  fi
}

health() {
  local waited=0
  while :; do
    if systemctl is-active --quiet caddy && systemctl is-active --quiet keepalived && "$HEALTH"; then
      log "healthy: caddy and keepalived active, health check passes"
      return 0
    fi
    [ "$waited" -ge "$TIMEOUT" ] && break
    sleep 1; waited=$((waited + 1))
  done
  log "UNHEALTHY after ${TIMEOUT}s: caddy=$(systemctl is-active caddy || true) keepalived=$(systemctl is-active keepalived || true)"
  return 1
}

# Restore the backed-up files, then prove it: each restored file equals its
# copy, each file the deploy added is gone, the services restart and the
# node is healthy. Exits 1 (rolled back, verified) or 3 (not verified).
rollback() {
  log "ROLLBACK: restoring live files from $B"
  local name dest mode bad=()
  while read -r name dest mode; do
    has "$name" || continue
    rm -f -- "$R$dest.new-$TS" || true   # a half-finished install_one
    if [ -e "$B/files/$name" ]; then
      { cp -p "$B/files/$name" "$R$dest.rb-$TS" && mv -f "$R$dest.rb-$TS" "$R$dest"; } || true
      cmp -s "$B/files/$name" "$R$dest" || bad+=("$dest not restored")
    else
      rm -f -- "${R}${dest:?}" || true
      [ ! -e "$R$dest" ] || bad+=("$dest (new) not removed")
    fi
  done < <(manifest)
  systemctl daemon-reload || bad+=("daemon-reload failed")
  systemctl restart caddy || bad+=("caddy restart failed")
  systemctl restart keepalived || bad+=("keepalived restart failed")
  health || bad+=("node unhealthy")
  if [ ${#bad[@]} -eq 0 ]; then
    log "ROLLBACK verified: previous files back (compared with $B) and node healthy"
    exit 1
  fi
  log "ROLLBACK NOT verified: $(printf '%s; ' "${bad[@]}")backup kept in $B"
  exit 3
}

# One apply per node, whoever runs it.
node_lock() {
  mkdir -p "$R/run/lock"
  exec 9> "$R/run/lock/homelab-caddy.lock"
  flock -n 9 || { log "another Caddy deploy is applying on this node"; exit 75; }
}

case "$ACTION" in
  plan)
    validate
    c="$(changed)"
    if [ -z "$c" ]; then log "no changes"; else log "would change: $(echo "$c" | tr '\n' ' ')"; fi ;;
  apply)
    node_lock
    validate
    c="$(changed)"
    if [ -z "$c" ]; then log "no changes; nothing applied"; exit 0; fi
    umask 077
    mkdir -p "$B/files"
    echo "$c" > "$B/.changed"
    while read -r name dest mode; do
      has "$name" || continue
      if [ -e "$R$dest" ]; then cp -p "$R$dest" "$B/files/$name"; fi
    done < <(manifest)
    cp "$S/MANIFEST" "$B/MANIFEST"
    log "backed up $(wc -l < "$B/.changed") live file(s) to $B"
    if ! install_changed; then rollback; fi
    log "installed: $(tr '\n' ' ' < "$B/.changed")"
    if ! activate; then
      log "FAIL: activation failed"; rollback
    fi
    if ! health; then rollback; fi ;;
  health)
    health ;;
  cleanup)
    rm -rf -- "${S:?}" ;;
  *)
    echo "unknown action: $ACTION" >&2; exit 2 ;;
esac
