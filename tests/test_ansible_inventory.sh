#!/usr/bin/env bash
# Logins come from inventory/hosts.yml ssh_user (iac/ansible/inventory/homelab.py),
# not from host_vars (scripts/check-ansible-inventory.py refuses copies).

inv_copy() {
  A="$SANDBOX/r"
  mkdir -p "$A/iac/ansible" "$A/scripts"
  cp -r "$REPO_DIR/inventory" "$A/"
  cp -r "$REPO_DIR/iac/ansible/inventory" "$A/iac/ansible/"
  cp -r "$REPO_DIR/iac/docker" "$A/iac/"
  cp "$REPO_DIR/scripts/check-ansible-inventory.py" "$A/scripts/"
}

hostvar() { # host key
  HOMELAB_INVENTORY_LIVE=0 python3 "$A/iac/ansible/inventory/homelab.py" --list |
    python3 -c "import json,sys; print(json.load(sys.stdin)['_meta']['hostvars']['$1'].get('$2'))"
}

test_ssh_user_becomes_ansible_user_except_on_proxmox_nodes() {
  inv_copy
  assert_eq "$(hostvar kwsdisplay ansible_user)" "npburney"
  assert_eq "$(hostvar homeassistant ansible_user)" "root"
  assert_eq "$(hostvar pve-core ansible_user)" "{{ ansible_admin_user }}"
  assert_eq "$(hostvar tvpc ansible_user)" "None"
}

test_host_vars_may_not_copy_login_or_address() {
  inv_copy
  python3 "$A/scripts/check-ansible-inventory.py" > "$SANDBOX/p.log" 2>&1 || fail "$(cat "$SANDBOX/p.log")"
  printf 'ansible_user: npburney\nansible_host: 10.0.0.1\n' >> "$A/iac/ansible/inventory/host_vars/kwsdisplay.yml"
  RC=0; python3 "$A/scripts/check-ansible-inventory.py" > "$SANDBOX/p.log" 2>&1 || RC=$?
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/p.log" "host_vars/kwsdisplay.yml sets ansible_user; record \`ssh_user\`"
  assert_file_contains "$SANDBOX/p.log" "host_vars/kwsdisplay.yml sets ansible_host; record \`ip\`"
}

test_no_answering_node_fails_the_live_inventory() {
  inv_copy
  # tests/fakes/ssh answers no pvesh query here, like an unreachable cluster.
  RC=0; python3 "$A/iac/ansible/inventory/homelab.py" --list > "$SANDBOX/inv.json" 2> "$SANDBOX/inv.err" || RC=$?
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/inv.err" "no Proxmox node answered"
  assert_file_contains "$SANDBOX/inv.err" "HOMELAB_INVENTORY_LIVE=0 uses the recorded node and state"
  HOMELAB_INVENTORY_LIVE=0 python3 "$A/iac/ansible/inventory/homelab.py" --list > "$SANDBOX/inv.json" || fail "offline inventory failed"
}

test_k3s_guests_come_from_the_role() {
  inv_copy
  sed -i 's/name: k3s-gpu/name: kube-gpu/' "$A/inventory/hosts.yml"
  HOMELAB_INVENTORY_LIVE=0 python3 "$A/iac/ansible/inventory/homelab.py" --list > "$SANDBOX/inv.json"
  assert_eq "$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["k3s_guests"]["hosts"])))' "$SANDBOX/inv.json")" "vm-120 vm-121 vm-122"
}
