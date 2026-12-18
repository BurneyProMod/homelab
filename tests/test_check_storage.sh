#!/usr/bin/env bash
# scripts/check-storage.sh: which node facts count as findings, and an
# unreachable node as "could not check".

# Two healthy nodes.
storage_setup() {
  mkdir -p "$SANDBOX/inv"
  cp "$REPO_DIR"/tests/fixtures/inventory/*.yml "$SANDBOX/inv/"
  printf 'proxmox_cluster:\n  nodes: [pve-a, pve-b]\n' >> "$SANDBOX/inv/hosts.yml"
  local n
  for n in pve-a pve-b; do
    printf 'storage local active\nstorage synology-ha active\nrootfs 101 clean\nend\n' > "$SANDBOX/storage-facts-$n"
  done
}
check() {
  RC=0
  HOMELAB_INVENTORY_DIR="$SANDBOX/inv" bash "$REPO_DIR/scripts/check-storage.sh" > "$SANDBOX/out.log" 2>&1 || RC=$?
}

test_clean_cluster_passes() {
  storage_setup; check
  assert_eq "$RC" 0 "$(cat "$SANDBOX/out.log")"
  assert_file_contains "$SANDBOX/out.log" "OK    pve-b CT 101 rootfs clean"
}

test_errors_state_inactive_storage_and_kernel_error_each_fail() {
  local fact
  for fact in 'rootfs 113 clean with errors' 'storage synology-ha inactive' \
              'kernel 2026-12-17T02:00:08 pve-a kernel: EXT4-fs error (device loop1): bad block bitmap checksum'; do
    storage_setup
    printf '%s\nend\n' "$fact" >> "$SANDBOX/storage-facts-pve-a"
    sed -i '0,/^end$/{/^end$/d}' "$SANDBOX/storage-facts-pve-a"   # one "end", last
    check
    assert_eq "$RC" 1 "$fact: $(cat "$SANDBOX/out.log")"
    assert_file_contains "$SANDBOX/out.log" "FAIL  pve-a"
  done
}

test_unreachable_node_is_could_not_check() {
  storage_setup; touch "$SANDBOX/node-down-pve-b"
  check
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/out.log" "ERROR pve-b: could not collect storage facts"
  assert_file_contains "$SANDBOX/out.log" "OK    pve-a CT 101 rootfs clean"
}
