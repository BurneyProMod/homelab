#!/usr/bin/env bash
# iac/ansible/playbooks/tasks/vzdump-staging-size.yml (local ansible run).

G=$((1024 ** 3))
staging() { # free_bytes lxcs_json
  printf '[defaults]\ninventory = localhost,\ncollections_path = %s\n' \
    "$REPO_DIR/iac/ansible/collections" > "$SANDBOX/ansible.cfg"
  printf '{"vzdump_free_bytes": %s, "vzdump_lxcs": %s}\n' "$1" "$2" > "$SANDBOX/vars.json"
  RC=0
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/ansible-tmp" \
    "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" "$REPO_DIR/tests/ansible/vzdump-staging.yml" \
    -e "@$SANDBOX/vars.json" > "$SANDBOX/out.log" 2>&1 || RC=$?
}

test_stopped_container_is_sized_by_allocated_disk() {
  # Old check: largest = 1G (the stopped one reports disk 0), so it passed.
  staging $((22 * G)) "[{\"vmid\":1,\"status\":\"running\",\"disk\":$G,\"maxdisk\":$((8 * G))},{\"vmid\":2,\"status\":\"stopped\",\"disk\":0,\"maxdisk\":$((20 * G))}]"
  assert_eq "$RC" 2 "exit ($(tail -5 "$SANDBOX/out.log"))"
  assert_file_contains "$SANDBOX/out.log" "needs up to 20.0G"
}

test_enough_room_passes() {
  staging $((30 * G)) "[{\"vmid\":1,\"status\":\"running\",\"disk\":$G,\"maxdisk\":$((8 * G))},{\"vmid\":2,\"status\":\"stopped\",\"disk\":0,\"maxdisk\":$((20 * G))}]"
  assert_eq "$RC" 0 "exit ($(tail -5 "$SANDBOX/out.log"))"
}

test_running_container_uses_used_space() {
  staging $((10 * G)) "[{\"vmid\":1,\"status\":\"running\",\"disk\":$((2 * G)),\"maxdisk\":$((100 * G))}]"
  assert_eq "$RC" 0 "exit ($(tail -5 "$SANDBOX/out.log"))"
}

test_unknown_size_fails_safely() {
  staging $((100 * G)) '[{"vmid":7,"status":"stopped","disk":0}]'
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "Cannot determine the size of container(s) 7"
}
