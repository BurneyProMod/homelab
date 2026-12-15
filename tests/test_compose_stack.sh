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
  gluetun:
    image: gluetun:1
    volumes: ["./vpn:/gluetun"]
    environment:
      KEY: "${VPN_KEY:?set VPN_KEY}"
    secrets: [wgkey]
  qbit:
    image: qbit:1
    network_mode: "service:gluetun"
  proxy:
    build: {context: ./proxy}
secrets:
  wgkey: {file: ./secret/wg.key}
YML
  echo "listen 80;" > "$r/conf/nested/web.conf"
  echo "[Interface]" > "$r/vpn/wg.conf"
  echo "FROM alpine" > "$r/proxy/Dockerfile"
  echo "notes" > "$r/README.md"
  echo "VPN_KEY=sekrit-vpn-key-123" > "$SANDBOX/secrets/docker-app.env"
  mkdir -p "$SANDBOX/secrets/docker-app.files/secret"
  echo "wg-private-key-AAA" > "$SANDBOX/secrets/docker-app.files/secret/wg.key"
  echo 'export GREETING="hello world" # comment' > "$SANDBOX/secrets/docker-app.tmpl.env"
  echo "greeting={{ stack_secrets.GREETING }}" > "$r/conf/nested/app.ini.j2"
  rm -f "$SANDBOX/bin/docker"
  cp "$REPO_DIR/tests/fixtures/fake-docker.py" "$SANDBOX/bin/docker"
  chmod +x "$SANDBOX/bin/docker"
  printf '[defaults]\ninventory = localhost,\nroles_path = %s\nlocalhost_warning = False\n' \
    "$REPO_DIR/iac/ansible/roles" > "$SANDBOX/ansible.cfg"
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
no_stage_left() { [ -z "$(find "$SANDBOX/tmp" -maxdepth 1 -name 'compose-app-*')" ] || fail "stage dir left"; }

test_first_deploy_creates_nested_dirs_and_starts_the_stack() {
  stack_setup; mkdir -p "$SANDBOX/tmp"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  [ -f "$(LIVE)/conf/nested/web.conf" ] || fail "nested file not deployed"
  assert_eq "$(stat -c %a "$(LIVE)/.env")" 600
  assert_eq "$(docker_calls)" "up -d"
  no_stage_left
}

test_check_mode_validates_the_candidate_and_changes_nothing() {
  deployed
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play --check --diff
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_file_contains "$SANDBOX/play.log" "restart: web"
  assert_eq "$(cat "$(LIVE)/conf/nested/web.conf")" "listen 80;"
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

test_config_change_restarts_only_the_mounting_service() {
  deployed
  echo "listen 81;" > "$(REPO)/conf/nested/web.conf"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls)" "restart web"
  [ ! -e "$SANDBOX/rb/compose-rollback-app.tar" ] || fail "rollback copy not removed after success"
}

test_gluetun_config_restarts_gluetun_then_qbit() {
  deployed
  echo "PrivateKey = x" >> "$(REPO)/vpn/wg.conf"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "restart gluetun|restart qbit|"
}

test_recreated_gluetun_recreates_qbit() {
  deployed
  sed -i 's/gluetun:1/gluetun:2/' "$(REPO)/compose.yaml"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls | tr '\n' '|')" "up -d|up -d --force-recreate --no-deps qbit|"
}

test_build_input_change_rebuilds_only_that_service() {
  deployed
  echo "RUN true" >> "$(REPO)/proxy/Dockerfile"
  play
  assert_eq "$RC" 0 "$(tail -30 "$SANDBOX/play.log")"
  assert_eq "$(docker_calls)" "up -d --build proxy"
}

test_unmounted_file_is_reported_and_restarts_nothing() {
  deployed
  echo "more" >> "$(REPO)/README.md"
  play
  assert_eq "$RC" 0
  assert_eq "$(docker_calls)" ""
  assert_file_contains "$SANDBOX/play.log" "changed files no service mounts (nothing restarted for them): README.md"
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
  assert_file_contains "$SANDBOX/play.log" "previous files restored"
  [ -f "$SANDBOX/rb/compose-rollback-app.tar" ] || fail "rollback copy not kept after failure"
  assert_eq "$(docker_calls | tr '\n' '|')" "restart web|up -d|restart web|"
}

test_rollback_removes_files_the_failed_deploy_added() {
  deployed
  echo "BADNEW" > "$SANDBOX/unhealthy-web"
  echo "BADNEW" > "$(REPO)/conf/nested/extra.conf"
  play
  assert_eq "$RC" 2
  [ ! -e "$(LIVE)/conf/nested/extra.conf" ] || fail "new file left after rollback"
}

test_failed_up_rolls_back() {
  deployed
  sed -i 's/nginx:1/nginx:2/' "$(REPO)/compose.yaml"
  touch "$SANDBOX/fail-up"
  play
  assert_eq "$RC" 2
  assert_file_contains "$(LIVE)/compose.yaml" "nginx:1"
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
  assert_eq "$(docker_calls | tr '\n' '|')" "restart gluetun|restart qbit|"
  assert_file_lacks "$SANDBOX/play.log" "wg-private-key"
  assert_eq "$(cat "$(LIVE)/secret/wg.key")" "wg-private-key-BBB"
}

test_template_secrets_follow_dotenv_rules() {
  deployed
  assert_eq "$(cat "$(LIVE)/conf/nested/app.ini")" "greeting=hello world"
}

test_template_secret_with_interpolation_is_refused() {
  deployed
  echo 'GREETING=pa$word' > "$SANDBOX/secrets/docker-app.tmpl.env"
  play
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/play.log" "dotenv line 1: GREETING: interpolation is not supported"
  assert_file_lacks "$SANDBOX/play.log" 'pa$word'
  assert_eq "$(cat "$(LIVE)/conf/nested/app.ini")" "greeting=hello world"
}

test_check_mode_reports_no_changes_for_staging() {
  deployed
  play --check
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/play.log" "changed=0"
}
