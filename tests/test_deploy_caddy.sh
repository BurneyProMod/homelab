#!/usr/bin/env bash
# scripts/deploy-caddy.sh + scripts/lib/caddy-node.sh against two fake LXCs.

caddy_setup() {
  export CADDY_SRC="$SANDBOX/caddy-src" CADDY_SECRET_FILE="$SANDBOX/caddy.env" CADDY_PAIR_LOCK="$SANDBOX/pair.lock"
  cp -r "$REPO_DIR/config/caddy" "$CADDY_SRC"
  echo "# NEW" >> "$CADDY_SRC/Caddyfile"
  echo "CLOUDFLARE_API_TOKEN=tok-s3cret-value" > "$CADDY_SECRET_FILE"
  local id f
  # Live state: what the old deploy left (the repo files without "# NEW").
  for id in 101 103; do
    f="$SANDBOX/lxc/$id"
    mkdir -p "$f/etc/caddy" "$f/usr/local/sbin" "$f/etc/keepalived" "$f/etc/systemd/system/caddy.service.d" "$f/root"
    cp "$REPO_DIR/config/caddy/Caddyfile" "$f/etc/caddy/Caddyfile"
    echo "CLOUDFLARE_API_TOKEN=tok-s3cret-value" > "$f/etc/caddy/caddy.env"; chmod 600 "$f/etc/caddy/caddy.env"
    cp "$REPO_DIR/config/caddy/check_caddy.sh" "$REPO_DIR/config/caddy/crossroutes.sh" "$f/usr/local/sbin/"
    cp "$REPO_DIR/config/caddy/crossroute.service" "$f/etc/systemd/system/"
    echo "old keepalived" > "$f/etc/keepalived/keepalived.conf"
    echo "old dropin" > "$f/etc/systemd/system/caddy.service.d/envfile.conf"
  done
  mkdir -p "$SANDBOX/lxcbin"
  cat > "$SANDBOX/lxcbin/caddy" <<'SH'
#!/bin/bash
case "$1" in
  list-modules) echo dns.providers.cloudflare; seq 1 200000 ;;  # long, like the real list (SIGPIPE case)
  validate)
    [ -e "$SANDBOX/fail-validate-$LXC_ID" ] && { echo "Error: adapting config: bad" >&2; exit 1; }
    [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || { echo "Error: env not loaded" >&2; exit 1; }
    ! grep -q BROKEN "${@: -1}" || { echo "Error: unrecognized directive BROKEN" >&2; exit 1; } ;;
esac
SH
  cat > "$SANDBOX/lxcbin/keepalived" <<'SH'
#!/bin/bash
! grep -q BROKEN "${@: -1}"
SH
  cat > "$SANDBOX/lxcbin/systemd-analyze" <<'SH'
#!/bin/bash
! grep -q BROKEN "${@: -1}"
SH
  cat > "$SANDBOX/lxcbin/systemctl" <<'SH'
#!/bin/bash
echo "lxc$LXC_ID systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-active) exit 0 ;;
  reload|restart) [ -e "$SANDBOX/fail-$1-$LXC_ID" ] && exit 1 ;;
esac
exit 0
SH
  # Installing a file fails on a node flagged fail-install (mid-way: Caddyfile
  # and caddy.env are installed before keepalived.conf).
  cat > "$SANDBOX/lxcbin/chmod" <<'SH'
#!/bin/bash
[ -e "$SANDBOX/fail-install-$LXC_ID" ] && [[ "$*" == *keepalived.conf.new-* ]] && exit 1
exec /bin/chmod "$@"
SH
  # Restoring a backed-up file fails on a node flagged fail-restore.
  cat > "$SANDBOX/lxcbin/mv" <<'SH'
#!/bin/bash
[ -e "$SANDBOX/fail-restore-$LXC_ID" ] && [[ "$*" == *.rb-* ]] && exit 1
exec /bin/mv "$@"
SH
  # Unhealthy only while the new Caddyfile is live on a node flagged unhealthy.
  cat > "$SANDBOX/lxcbin/health" <<'SH'
#!/bin/bash
[ -e "$SANDBOX/unhealthy-$LXC_ID" ] && grep -q "# NEW" "$ROOT/etc/caddy/Caddyfile" && exit 1
exit 0
SH
  chmod +x "$SANDBOX/lxcbin/"*
}
deploy() { RC=0; bash "$REPO_DIR/scripts/deploy-caddy.sh" "$@" > "$SANDBOX/d.log" 2>&1 || RC=$?; }
live() { echo "$SANDBOX/lxc/$1$2"; }
is_new() { grep -q "# NEW" "$(live "$1" /etc/caddy/Caddyfile)"; }
no_stage_left() { [ -z "$(find "$SANDBOX/lxc" -maxdepth 3 -name 'caddy-stage-*')" ] || fail "stage dir left behind"; }

test_check_mode_changes_nothing_live() {
  caddy_setup
  deploy
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
  assert_file_contains "$SANDBOX/d.log" "would change: Caddyfile keepalived.conf envfile.conf"
  ! is_new 101 && ! is_new 103 || fail "live Caddyfile changed in check mode"
  assert_eq "$(count_calls systemctl)" 0
  no_stage_left
}

test_invalid_candidate_is_rejected_before_any_node_changes() {
  caddy_setup
  echo "BROKEN" >> "$CADDY_SRC/Caddyfile"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "unrecognized directive BROKEN"
  assert_file_contains "$SANDBOX/d.log" "no live file was changed"
  ! is_new 101 && ! is_new 103 || fail "live changed"
  assert_eq "$(count_calls systemctl)" 0
}

test_invalid_keepalived_is_rejected() {
  caddy_setup
  echo "BROKEN" >> "$CADDY_SRC/keepalived.conf.tmpl"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "keepalived.conf does not validate"
}

test_validation_failure_on_second_node_stops_the_first_too() {
  caddy_setup
  touch "$SANDBOX/fail-validate-103"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "candidate Caddyfile does not validate"
  assert_file_contains "$SANDBOX/d.log" "Validation failed; no live file was changed."
  ! is_new 101 || fail "101 was changed although 103 failed validation"
}

test_apply_deploys_backup_node_first_with_per_node_keepalived() {
  caddy_setup
  deploy --apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/d.log")"
  is_new 101 && is_new 103 || fail "not deployed"
  grep -q "priority 100" "$(live 101 /etc/keepalived/keepalived.conf)" || fail "101 priority"
  grep -q "priority 150" "$(live 103 /etc/keepalived/keepalived.conf)" || fail "103 priority"
  # addresses come from the inventory (tests/fixtures/inventory-edge.yml), not the script
  grep -q "unicast_src_ip 192.0.2.40" "$(live 101 /etc/keepalived/keepalived.conf)" || fail "101 src"
  grep -A1 "unicast_peer" "$(live 101 /etc/keepalived/keepalived.conf)" | grep -q "192.0.2.42" || fail "101 peer"
  grep -q "unicast_src_ip 192.0.2.42" "$(live 103 /etc/keepalived/keepalived.conf)" || fail "103 src"
  assert_eq "$(stat -c %a "$(live 103 /etc/caddy/caddy.env)")" 600
  first="$(grep -m1 -o 'lxc[0-9]* systemctl' "$FAKE_LOG")"
  assert_eq "$first" "lxc101 systemctl"
  # Rollback copies of exactly the changed files.
  rb="$(find "$SANDBOX/lxc/103/root" -maxdepth 1 -name 'caddy-rollback-*')"
  [ -f "$rb/files/Caddyfile" ] || fail "no rollback copy"
  [ ! -e "$rb/files/caddy.env" ] || fail "unchanged file backed up"
  ! grep -q "# NEW" "$rb/files/Caddyfile" || fail "rollback copy is the new file"
  no_stage_left
}

test_only_what_changed_is_activated() {
  caddy_setup
  deploy --apply
  : > "$FAKE_LOG"
  echo "# NEW2" >> "$CADDY_SRC/Caddyfile"
  deploy --apply
  assert_eq "$RC" 0
  assert_eq "$(count_calls 'lxc103 systemctl reload caddy')" 1
  assert_eq "$(count_calls 'restart caddy')" 0
  assert_eq "$(count_calls "reload keepalived")" 0
  assert_eq "$(count_calls daemon-reload)" 0
}

test_env_change_restarts_caddy() {
  caddy_setup
  deploy --apply
  : > "$FAKE_LOG"
  echo "EXTRA=1" >> "$CADDY_SECRET_FILE"
  deploy --apply
  assert_eq "$RC" 0
  assert_eq "$(count_calls 'lxc101 systemctl restart caddy')" 1
}

test_no_changes_means_no_service_calls() {
  caddy_setup
  deploy --apply
  : > "$FAKE_LOG"
  deploy --apply
  assert_eq "$RC" 0
  assert_eq "$(count_calls systemctl)" 0
  assert_file_contains "$SANDBOX/d.log" "no changes; nothing applied"
}

test_failed_reload_rolls_back_and_stops_before_the_peer() {
  caddy_setup
  touch "$SANDBOX/fail-reload-101"
  deploy --apply
  assert_eq "$RC" 1
  ! is_new 101 || fail "101 not rolled back"
  ! is_new 103 || fail "103 touched after 101 failed"
  assert_file_contains "$SANDBOX/d.log" "ROLLBACK verified"
  assert_file_contains "$SANDBOX/d.log" "LXC 101 failed; rollback verified"
  assert_eq "$(cat "$(live 101 /etc/keepalived/keepalived.conf)")" "old keepalived"
  assert_eq "$(count_calls lxc103)" 0
}

test_failed_install_midway_rolls_back_what_was_installed() {
  caddy_setup
  touch "$SANDBOX/fail-install-101"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "FAIL: cannot install /etc/keepalived/keepalived.conf"
  assert_file_contains "$SANDBOX/d.log" "ROLLBACK verified"
  ! is_new 101 || fail "Caddyfile installed before the failure was not rolled back"
  assert_eq "$(cat "$(live 101 /etc/keepalived/keepalived.conf)")" "old keepalived"
  [ -z "$(find "$SANDBOX/lxc/101" -name '*.new-*')" ] || fail "half-installed temp file left"
  ! is_new 103 || fail "103 touched"
}

test_unverifiable_rollback_is_reported_as_such() {
  caddy_setup
  touch "$SANDBOX/fail-reload-101" "$SANDBOX/fail-restart-101"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "ROLLBACK NOT verified: caddy restart failed; keepalived restart failed;"
  assert_file_contains "$SANDBOX/d.log" "rollback could NOT be verified: check it by hand"
  ! is_new 103 || fail "103 touched"
}

test_file_that_cannot_be_restored_fails_verification() {
  caddy_setup
  touch "$SANDBOX/fail-reload-101" "$SANDBOX/fail-restore-101"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "ROLLBACK NOT verified: /etc/caddy/Caddyfile not restored;"
  assert_file_contains "$SANDBOX/d.log" "rollback could NOT be verified"
}

test_node_lock_blocks_a_second_apply_on_that_node() {
  caddy_setup
  mkdir -p "$SANDBOX/lxc/101/run/lock"
  exec 7> "$SANDBOX/lxc/101/run/lock/homelab-caddy.lock"
  flock -n 7 || fail "test could not take the node lock"
  deploy --apply
  exec 7>&-
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "another Caddy deploy is applying on this node"
  assert_file_contains "$SANDBOX/d.log" "LXC 101 is busy"
  ! is_new 101 && ! is_new 103 || fail "changed while locked"
}

test_pair_lock_makes_apply_one_operation() {
  caddy_setup
  exec 6> "$CADDY_PAIR_LOCK"
  flock -n 6 || fail "test could not take the pair lock"
  deploy --apply
  local apply_rc="$RC"
  deploy   # a check does not need the lock
  exec 6>&-
  assert_eq "$apply_rc" 75
  assert_eq "$RC" 0
  ! is_new 101 && ! is_new 103 || fail "changed while the pair was locked"
  assert_eq "$(count_calls systemctl)" 0
}

test_unhealthy_second_node_rolls_back_and_reports_mixed_pair() {
  caddy_setup
  touch "$SANDBOX/unhealthy-103"
  deploy --apply
  assert_eq "$RC" 1
  is_new 101 || fail "101 should stay deployed"
  ! is_new 103 || fail "103 not rolled back"
  assert_file_contains "$SANDBOX/d.log" "runs mixed configs"
}

test_unreachable_node_blocks_apply() {
  caddy_setup
  touch "$SANDBOX/lxc-down-103"
  deploy --apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/d.log" "could not stage on LXC 103"
  ! is_new 101 || fail "101 changed although 103 could not be staged"
}

test_secret_never_printed() {
  caddy_setup
  touch "$SANDBOX/fail-validate-101"
  deploy --apply
  deploy
  assert_file_lacks "$SANDBOX/d.log" "tok-s3cret-value"
  assert_file_lacks "$FAKE_LOG" "tok-s3cret-value"
}

test_rejects_unknown_args_and_nodes() {
  caddy_setup
  deploy --bogus; assert_eq "$RC" 2
  deploy --apply --node 999; assert_eq "$RC" 2
  assert_eq "$(count_calls ssh)" 0
}

test_single_node_option() {
  caddy_setup
  deploy --apply --node 103
  assert_eq "$RC" 0
  is_new 103 && ! is_new 101 || fail "--node 103 not honoured"
}

pair_facts() { # inventory file -> RC and $SANDBOX/pf.log from load_caddy_pair + generate_keepalived 101
  RC=0
  CADDY_INVENTORY="$1" CADDY_SRC="${2:-$REPO_DIR/config/caddy}" bash -c \
    "source '$REPO_DIR/scripts/lib/caddy-pair.sh' && load_caddy_pair && generate_keepalived 101" \
    > "$SANDBOX/pf.log" 2>&1 || RC=$?
}

test_pair_settings_come_from_the_inventory_and_must_differ() {
  local inv="$SANDBOX/inv.yml"
  pair_facts "$CADDY_INVENTORY"
  assert_eq "$RC" 0 "$(cat "$SANDBOX/pf.log")"
  assert_file_contains "$SANDBOX/pf.log" "router_id Caddy101"
  sed 's/priority: 150/priority: 100/' "$CADDY_INVENTORY" > "$inv"
  pair_facts "$inv"; assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pf.log" "both edge guests have the same priority (100)"
  sed 's/router_id: Caddy103, //' "$CADDY_INVENTORY" > "$inv"
  pair_facts "$inv"; assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pf.log" "103: keepalived.router_id '' missing"
  sed '/id: 103/d' "$CADDY_INVENTORY" > "$inv"
  pair_facts "$inv"; assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pf.log" "expected 2 guests with role edge, found 1"
}

test_unfilled_template_placeholder_fails() {
  mkdir -p "$SANDBOX/src"
  cp "$REPO_DIR/config/caddy/keepalived.conf.tmpl" "$SANDBOX/src/"
  echo '    nopreempt ${NOPREEMPT}' >> "$SANDBOX/src/keepalived.conf.tmpl"
  pair_facts "$CADDY_INVENTORY" "$SANDBOX/src"
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/pf.log" "has a placeholder caddy-pair.sh does not fill"
}

test_reload_alias_is_gone() {
  # --apply is the only way to deploy; an old --reload habit fails safely.
  caddy_setup
  deploy --reload
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/d.log" "unknown argument: --reload"
}
