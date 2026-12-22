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

# The real node script, with fake pvesm, pct and journalctl on pve-a; ssh works.
# $1: which command fails ("" for none). The kernel log has no ext4 errors.
node_commands() {
  local d="$SANDBOX/nodebin-pve-a" fail="$1" c
  mkdir -p "$d"
  cat > "$d/pvesm" <<'SH'
#!/bin/sh
[ "$1" = status ] && printf 'Name Type Status Total Used Available %%\nlocal dir active 1 1 1 1%%\n'
[ "$1" = path ] && echo /dev/fake-101
exit 0
SH
  printf '#!/bin/sh\n[ "$1" = list ] && printf "VMID Status Lock Name\\n101 running caddy\\n"\n[ "$1" = config ] && echo "rootfs: local:101/disk.raw,size=8G"\nexit 0\n' > "$d/pct"
  printf '#!/bin/sh\necho "Filesystem state:         clean"\n' > "$d/dumpe2fs"
  printf '#!/bin/sh\necho "2026-12-22T01:00:00 pve-a kernel: usb 1-1: new device"\n' > "$d/journalctl"
  for c in "$d"/*; do chmod +x "$c"; done
  case "$fail" in
    pvesm) printf '#!/bin/sh\necho "ipcc_send_rec failed" >&2\nexit 255\n' > "$d/pvesm" ;;
    pct|journalctl) printf '#!/bin/sh\nexit 1\n' > "$d/$fail" ;;
  esac
}

test_real_node_script_clean_node_passes() {
  storage_setup; node_commands ""
  check
  assert_eq "$RC" 0 "$(cat "$SANDBOX/out.log")"
  assert_file_contains "$SANDBOX/out.log" "OK    pve-a storage local active"
  assert_file_contains "$SANDBOX/out.log" "OK    pve-a CT 101 rootfs clean"
}

test_failed_node_command_is_could_not_check() {
  local c
  for c in pvesm pct journalctl; do
    storage_setup; rm -rf "$SANDBOX/nodebin-pve-a"; node_commands "$c"
    check
    assert_eq "$RC" 2 "$c fails: $(cat "$SANDBOX/out.log")"
    assert_file_contains "$SANDBOX/out.log" "ERROR pve-a: $c"
  done
}
