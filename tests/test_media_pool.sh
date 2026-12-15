#!/usr/bin/env bash
# Media pool protection: scripts/compose_policy.py and
# iac/ansible/playbooks/media-pool-guard.yml (local run into the sandbox).

binds() {
  RC=0
  python3 -c "
import sys, yaml; sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import unguarded_binds
print('\n'.join(unguarded_binds(yaml.safe_load(sys.stdin.read()), ['/data/pool'])))
" > "$SANDBOX/b.log" 2>&1 < "$SANDBOX/c.yaml" || RC=$?
}

test_unguarded_pool_binds_are_flagged() {
  cat > "$SANDBOX/c.yaml" <<'YML'
services:
  a: {volumes: ["/data/pool/x:/data", "/opt/a:/config", "named:/v"]}
  b: {volumes: [{type: bind, source: /data/pool/y, target: /y}]}
  c: {volumes: [{type: bind, source: /data/pool, target: /p, bind: {create_host_path: true}}]}
  d: {volumes: [{type: bind, source: /data/pool/z, target: /z, bind: {create_host_path: false}}]}
  e: {volumes: ["/data/poolside:/x"]}
YML
  binds
  assert_eq "$RC" 0 "$(cat "$SANDBOX/b.log")"
  assert_eq "$(wc -l < "$SANDBOX/b.log")" 3
  assert_file_contains "$SANDBOX/b.log" "a: /data/pool/x (short syntax"
  assert_file_contains "$SANDBOX/b.log" "b: /data/pool/y (needs"
  assert_file_contains "$SANDBOX/b.log" "c: /data/pool (needs"
}

test_repo_stacks_guard_the_pool() {
  RC=0
  python3 -c "
import sys, yaml, pathlib; sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import unguarded_binds
bad = [v for f in pathlib.Path('$REPO_DIR/iac/docker').glob('*/*/compose.yaml')
       for v in unguarded_binds(yaml.safe_load(f.read_text()), ['/data/pool'])]
print(bad); sys.exit(1 if bad else 0)" > "$SANDBOX/b.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "$(cat "$SANDBOX/b.log")"
}

test_docker_dropin_orders_after_pool_without_requiring_it() {
  printf '[defaults]\nlocalhost_warning = False\n' > "$SANDBOX/ansible.cfg"
  RC=0
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/at" \
    "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" "$REPO_DIR/iac/ansible/playbooks/media-pool-guard.yml" \
    -i burndev, -e ansible_connection=local -e ansible_become=false -e "ansible_python_interpreter=$REPO_DIR/iac/ansible/.venv/bin/python" \
    -e "media_pool_dropin_dir=$SANDBOX/docker.service.d" -e media_pool_daemon_reload=false \
    > "$SANDBOX/play.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "$(tail -20 "$SANDBOX/play.log")"
  f="$SANDBOX/docker.service.d/homelab-media-pool.conf"
  assert_file_contains "$f" "After=data-pool.mount"
  assert_file_contains "$f" "Wants=data-pool.mount"
  assert_file_lacks "$f" "Requires"
}

test_textfile_playbook_links_collectors_and_opens_the_dir() {
  printf '[defaults]\nlocalhost_warning = False\n' > "$SANDBOX/ansible.cfg"
  mkdir -p "$SANDBOX/tf" "$SANDBOX/deb"; echo 'smartmon_device_smart_healthy 1' > "$SANDBOX/deb/smartmon.prom"
  RC=0
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/at" \
    "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" "$REPO_DIR/iac/ansible/playbooks/burndev-textfile.yml" \
    -i burndev, -e ansible_connection=local -e ansible_become=false -e "ansible_python_interpreter=$REPO_DIR/iac/ansible/.venv/bin/python" \
    -e "textfile_dir=$SANDBOX/tf" -e "textfile_debian_dir=$SANDBOX/deb" \
    -e "textfile_owner=$(id -un)" -e "textfile_writer_group=$(id -gn)" \
    > "$SANDBOX/play.log" 2>&1 || RC=$?
  assert_eq "$RC" 0 "$(tail -20 "$SANDBOX/play.log")"
  assert_eq "$(stat -c %a "$SANDBOX/tf")" 1775
  assert_eq "$(cat "$SANDBOX/tf/smartmon.prom")" 'smartmon_device_smart_healthy 1'
  [ -L "$SANDBOX/tf/apt.prom" ] || fail "apt.prom not linked"
}
