#!/usr/bin/env bash
# iac/ansible/roles/compose_stack against localhost with a fake docker
# (tests/fixtures/fake-docker.py) and tests/ansible/compose-stack.yml.

LIVE() { echo "$SANDBOX/live/app"; }
REPO() { echo "$SANDBOX/repo/host1/app"; }

stack_setup() {
  local r; r="$(REPO)"
  mkdir -p "$r/conf/nested" "$r/vpn" "$r/proxy" "$SANDBOX/secrets" "$SANDBOX/rb" "$SANDBOX/live"
  echo "$(LIVE)/compose.yaml" > "$r/live-path"
  cat > "$r/compose.yaml" <<'YML'
services:
  web:
    image: nginx:1
    volumes: ["./conf/nested:/etc/web"]
    x-homelab-on-change: {restart: [conf/]}
  gluetun:
    image: gluetun:1
    volumes: ["./vpn:/gluetun"]
    environment:
      KEY: "${VPN_KEY:?set VPN_KEY}"
    secrets: [wgkey]
    x-homelab-on-change: {restart: [vpn/, secret/wg.key]}
  qbit:
    image: qbit:1
    network_mode: "service:gluetun"
    depends_on: {gluetun: {condition: service_started, restart: true}}
  proxy:
    build: {context: ./proxy}
secrets:
  wgkey: {file: ./secret/wg.key}
x-homelab-no-restart: [README.md]
YML
  echo "listen 80;" > "$r/conf/nested/web.conf"
  echo "[Interface]" > "$r/vpn/wg.conf"
  echo "FROM alpine" > "$r/proxy/Dockerfile"
  echo "notes" > "$r/README.md"
  echo "VPN_KEY=sekrit-vpn-key-123" > "$SANDBOX/secrets/docker-app.env"
  mkdir -p "$SANDBOX/secrets/docker-app.files/secret"
  echo "wg-private-key-AAA" > "$SANDBOX/secrets/docker-app.files/secret/wg.key"
  echo 'GREETING: "hello world"' > "$SANDBOX/secrets/docker-app.tmpl.yml"
  echo "greeting={{ stack_secrets.GREETING }}" > "$r/conf/nested/app.ini.j2"
  rm -f "$SANDBOX/bin/docker"
  cp "$REPO_DIR/tests/fixtures/fake-docker.py" "$SANDBOX/bin/docker"
  chmod +x "$SANDBOX/bin/docker"
  local_ansible_cfg
}
play() {
  RC=0
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/ansible-tmp" TEST_STACKS=app \
    TMPDIR="$SANDBOX/tmp" \
    "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" "$REPO_DIR/tests/ansible/compose-stack.yml" "$@" \
    > "$SANDBOX/play.log" 2>&1 || RC=$?
}
deployed() { stack_setup; mkdir -p "$SANDBOX/tmp"; play; assert_eq "$RC" 0 "first deploy ($(tail -30 "$SANDBOX/play.log"))"; : > "$FAKE_LOG"; }
docker_calls() { grep -E "^docker compose -f [^ ]+ (up|restart)" "$FAKE_LOG" | sed -E 's/^docker compose -f [^ ]+ //' || true; }
LOCK() { echo "$SANDBOX/rb/compose-app.deploy"; }
no_lock_left() { [ ! -e "$(LOCK)" ] || fail "lock left: $(ls "$(LOCK)")"; }
ids() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(k+"="+d[k]["ID"] for k in sorted(d)))' "$SANDBOX/containers.json"; }
no_stage_left() { [ -z "$(find "$SANDBOX/tmp" -maxdepth 1 -name 'compose-app-*')" ] || fail "stage dir left"; }

test_first_deploy_creates_nested_dirs_and_starts_the_stack() {
  stack_setup; mkdir -p "$SANDBOX/tmp"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  [ -f "$(LIVE)/conf/nested/web.conf" ] || fail "nested file not deployed"
  assert_eq "$(stat -c %a "$(LIVE)/.env")" 600
  assert_eq "$(docker_calls)" "up -d"
  no_stage_left
  no_lock_left
}

test_check_mode_validates_the_candidate_and_changes_nothing() {
  deployed
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play --check --diff
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$SANDBOX/play.log" "restart (x-homelab-on-change): web"
  assert_eq "$(cat "$(LIVE)/conf/nested/web.conf")" "listen 80;"
  no_lock_left
  assert_eq "$(docker_calls)" ""
  assert_file_contains "$FAKE_LOG" "--project-directory $SANDBOX/tmp/compose-app-"
  no_stage_left
}

test_broken_candidate_fails_check_and_deploy_without_touching_live() {
  deployed
  echo "    BROKEN: 1" >> "$(REPO)/compose.yaml"
  play --check
  assert_eq "$RC" 2 "check should fail on the candidate"
  play
  assert_eq "$RC" 2
  assert_file_lacks "$(LIVE)/compose.yaml" "BROKEN"
  assert_eq "$(docker_calls)" ""
  no_stage_left
}

test_candidate_is_validated_with_its_own_env() {
  deployed
  echo "OTHER=1" > "$SANDBOX/secrets/docker-app.env"   # VPN_KEY removed
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "required variable VPN_KEY is missing"
  assert_file_contains "$(LIVE)/.env" "VPN_KEY=sekrit"
}

test_config_change_restarts_only_the_declared_service() {
  deployed
  local before; before="$(ids)"
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|restart web|"
  assert_eq "$(ids)" "$before" "a config-only change must not recreate containers"
  no_lock_left
}

# qbit follows gluetun's restart through depends_on restart: true, which
# Compose does itself (tests/integration/compose.sh shows it).
test_gluetun_config_restarts_gluetun() {
  deployed
  echo "PrivateKey = x" >> "$(REPO)/vpn/wg.conf"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|restart gluetun|"
}

test_image_change_is_reported_and_reconciled_by_up() {
  deployed

  sed -i 's/gluetun:1/gluetun:2/' "$(REPO)/compose.yaml"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|"
  assert_file_contains "$SANDBOX/play.log" "compose model: image gluetun; environment -; other -; new -; removed -"
}

test_env_change_is_reported_without_values() {
  deployed
  echo "VPN_KEY=sekrit-vpn-key-789" > "$SANDBOX/secrets/docker-app.env"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$SANDBOX/play.log" "compose model: image -; environment gluetun; other -"
  assert_file_lacks "$SANDBOX/play.log" "sekrit-vpn-key"
}

test_removed_service_is_reported() {
  deployed
  python3 - "$(REPO)/compose.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p)); del d["services"]["proxy"]; yaml.safe_dump(d, open(p, "w"))
PY
  rm -r "$(REPO)/proxy"
  play --check
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$SANDBOX/play.log" "removed proxy"
  assert_file_contains "$SANDBOX/play.log" "orphan services: proxy (kept"
}

test_build_input_change_rebuilds() {
  deployed
  echo "RUN true" >> "$(REPO)/proxy/Dockerfile"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls)" "up -d --build"
  assert_file_contains "$SANDBOX/play.log" "rebuild (build context changed): proxy"
}

test_no_restart_file_restarts_nothing() {
  deployed
  echo "more" >> "$(REPO)/README.md"
  play
  assert_eq "$RC" 0
  assert_eq "$(docker_calls)" "up -d"
}

test_undeclared_file_fails_check_and_deploy_and_is_rolled_back() {
  deployed
  echo "x" > "$(REPO)/notes.txt"
  play --check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "no service declares what to do when these change: notes.txt"
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "rollback verified"
  [ ! -e "$(LIVE)/notes.txt" ] || fail "undeclared file left live"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|"   # the rollback's up only
  no_lock_left
}

test_orphans_are_reported_not_removed_by_default() {
  deployed
  echo "oldsvc" > "$SANDBOX/orphans"
  sed -i 's/nginx:1/nginx:2/' "$(REPO)/compose.yaml"
  play
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/play.log" "orphan services: oldsvc (kept"
  assert_file_lacks "$FAKE_LOG" "--remove-orphans"
  play -e compose_stack_remove_orphans=true
  assert_file_contains "$FAKE_LOG" "up -d --remove-orphans"
}

test_unhealthy_after_deploy_rolls_back_files_and_restarts() {
  deployed
  echo "BADCONF" > "$SANDBOX/unhealthy-web"
  echo "listen BADCONF;" > "$(REPO)/conf/nested/web.conf"
  play
  assert_eq "$RC" 2
  assert_eq "$(cat "$(LIVE)/conf/nested/web.conf")" "listen 80;"
  assert_file_contains "$SANDBOX/play.log" "rollback verified: previous files restored (checksums verified), stack up and healthy"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|restart web|up -d|restart web|"
  no_lock_left
}

test_rollback_removes_files_the_failed_deploy_added() {
  deployed
  echo "BADNEW" > "$SANDBOX/unhealthy-web"
  echo "BADNEW" > "$(REPO)/conf/nested/extra.conf"
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "previous files restored (checksums verified), stack up and healthy"
  [ ! -e "$(LIVE)/conf/nested/extra.conf" ] || fail "new file left after rollback"
}

test_unverified_rollback_keeps_the_lock_until_recovery() {
  deployed
  sed -i 's/nginx:1/nginx:2/' "$(REPO)/compose.yaml"
  touch "$SANDBOX/fail-up"
  play
  assert_eq "$RC" 2
  assert_file_contains "$(LIVE)/compose.yaml" "nginx:1"
  assert_file_contains "$SANDBOX/play.log" "rollback NOT verified: up -d FAILED"
  [ -f "$(LOCK)/files.tar" ] || fail "rollback copy not kept"
  rm "$SANDBOX/fail-up"
  play
  assert_eq "$RC" 2 "deploy over an unrecovered stack"
  assert_file_contains "$SANDBOX/play.log" "compose-app.deploy exists"
  assert_file_contains "$(LIVE)/compose.yaml" "nginx:1"
  # Recovery needs only the live path and the lock, even if the next release is broken.
  echo 'GREETING: [invalid' > "$SANDBOX/secrets/docker-app.tmpl.yml"
  play -e compose_stack_recover=true
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  no_lock_left
  echo 'GREETING: "hello world"' > "$SANDBOX/secrets/docker-app.tmpl.yml"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$(LIVE)/compose.yaml" "nginx:2"
}

test_concurrent_deploy_is_refused_before_any_change() {
  deployed
  mkdir "$(LOCK)"
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play --check
  assert_eq "$RC" 2
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "another deploy of app is running"
  assert_eq "$(cat "$(LIVE)/conf/nested/web.conf")" "listen 80;"
  assert_eq "$(docker_calls)" ""
  [ -d "$(LOCK)" ] || fail "someone else's lock removed"
}

test_unreadable_container_state_fails_before_any_change() {
  deployed
  touch "$SANDBOX/fail-ps"
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "Cannot connect to the Docker daemon"
  assert_eq "$(cat "$(LIVE)/conf/nested/web.conf")" "listen 80;"
  no_lock_left
}

test_recover_without_a_lock_changes_nothing() {
  deployed
  play -e compose_stack_recover=true
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/play.log" "nothing to recover"
  assert_eq "$(docker_calls)" ""
}

test_service_unhealthy_before_the_deploy_does_not_block_it() {
  deployed
  echo "listen" > "$SANDBOX/unhealthy-gluetun"   # matches the live web.conf too: pre-existing
  echo "listen 82;" > "$(REPO)/conf/nested/web.conf"
  rm "$SANDBOX/unhealthy-gluetun"; echo "[Interface]" > "$SANDBOX/unhealthy-gluetun"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$SANDBOX/play.log" "already unhealthy before this deploy (not used to judge it): gluetun"
}

test_secrets_never_printed() {
  deployed
  echo "VPN_KEY=sekrit-vpn-key-456" > "$SANDBOX/secrets/docker-app.env"
  play --diff -v
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_lacks "$SANDBOX/play.log" "sekrit-vpn-key"
}

test_secret_file_is_installed_private_and_restarts_its_user() {
  deployed
  assert_eq "$(stat -c %a "$(LIVE)/secret/wg.key")" 600
  echo "wg-private-key-BBB" > "$SANDBOX/secrets/docker-app.files/secret/wg.key"
  play --diff
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|restart gluetun|"
  assert_file_lacks "$SANDBOX/play.log" "wg-private-key"
  assert_eq "$(cat "$(LIVE)/secret/wg.key")" "wg-private-key-BBB"
}

test_template_secrets_are_inserted_exactly_and_never_evaluated() {
  deployed
  printf '%s\n' 'GREETING: "a $b {{ 7*7 }} \"c\" # d\\e"' > "$SANDBOX/secrets/docker-app.tmpl.yml"
  play
  assert_eq "$RC" 0 "$(cat "$SANDBOX/play.log")"
  assert_eq "$(cat "$(LIVE)/conf/nested/app.ini")" 'greeting=a $b {{ 7*7 }} "c" # d\e'
  assert_file_lacks "$SANDBOX/play.log" '7*7'
}

test_bad_template_secrets_are_refused_without_showing_them() {
  deployed
  local bad
  for bad in 'GREETING: 0123456' 'GREETING: "sekrit-open' '- sekrit-list'; do
    echo "$bad" > "$SANDBOX/secrets/docker-app.tmpl.yml"
    play
    assert_eq "$RC" 2 "accepted: $bad"
    assert_file_lacks "$SANDBOX/play.log" 'sekrit-'
    assert_file_lacks "$SANDBOX/play.log" '0123456'
    assert_eq "$(cat "$(LIVE)/conf/nested/app.ini")" "greeting=hello world"
  done
}

test_an_unmigrated_secrets_file_stops_the_deploy() {
  deployed
  mv "$SANDBOX/secrets/docker-app.tmpl.yml" "$SANDBOX/secrets/docker-app.tmpl.env"
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "is no longer read"
}

test_migration_keeps_values_exactly_and_overwrites_nothing() {
  local d="$SANDBOX/mig"; mkdir -p "$d"
  printf '%s\n' 'export A="x y" # c' "B='lit \$z # w'" 'C=0123' 'D=yes' 'E=' 'F="q\"r\nnext"' > "$d/docker-s.tmpl.env"
  local py="$REPO_DIR/iac/ansible/.venv/bin/python"
  "$py" "$REPO_DIR/scripts/migrate-stack-secrets.py" "$d" > "$SANDBOX/m.log" 2>&1 || fail "$(cat "$SANDBOX/m.log")"
  assert_file_contains "$SANDBOX/m.log" "OK      docker-s.tmpl.yml: 6 value(s)"
  assert_eq "$(stat -c %a "$d/docker-s.tmpl.yml")" 600
  "$py" -c 'import sys, yaml
got = yaml.safe_load(open(sys.argv[1]))
assert got == {"A": "x y", "B": "lit $z # w", "C": "0123", "D": "yes", "E": "", "F": "q\"r\nnext"}, got' \
    "$d/docker-s.tmpl.yml" || fail "values changed"
  assert_file_lacks "$SANDBOX/m.log" "lit "
  [ -f "$d/docker-s.tmpl.env" ] || fail "original removed"
  "$py" "$REPO_DIR/scripts/migrate-stack-secrets.py" "$d" > "$SANDBOX/m.log" 2>&1 || fail "$(cat "$SANDBOX/m.log")"
  assert_file_contains "$SANDBOX/m.log" "ALREADY docker-s.tmpl.yml holds the same values"
  local other
  for other in 'A: "kept-secret"' '{not yaml'; do
    echo "$other" > "$d/docker-s.tmpl.yml"
    RC=0; "$py" "$REPO_DIR/scripts/migrate-stack-secrets.py" "$d" > "$SANDBOX/m.log" 2>&1 || RC=$?
    assert_eq "$RC" 1
    assert_file_contains "$SANDBOX/m.log" "FAILED  docker-s.tmpl.yml exists and does not hold"
    assert_file_lacks "$SANDBOX/m.log" "kept-secret"
    assert_file_lacks "$SANDBOX/m.log" "lit "
    assert_eq "$(cat "$d/docker-s.tmpl.yml")" "$other"
  done
  assert_eq "$(find "$d" -type f | wc -l)" 2 "temporary files left behind"
}

test_check_mode_reports_no_changes_for_staging() {
  deployed
  play --check
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/play.log" "changed=0"
}

test_custom_compose_name_and_no_templates() {
  stack_setup; mkdir -p "$SANDBOX/tmp"
  echo "$(LIVE)/docker-compose.yml" > "$(REPO)/live-path"
  rm "$(REPO)/conf/nested/app.ini.j2"
  play --diff
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$(LIVE)/docker-compose.yml" "nginx:1"
  [ ! -e "$(LIVE)/compose.yaml" ] || fail "extra compose file"
  assert_file_lacks "$SANDBOX/play.log" "sekrit-vpn-key"
  assert_file_lacks "$SANDBOX/play.log" "wg-private-key"
}
