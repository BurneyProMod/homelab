#!/usr/bin/env bash
# scripts/backup-metrics.sh vzdump coverage (by VMID identity).

dumpdir() { echo "$NAS_ROOT/backups/hosts/proxmox/$1/dump"; }
archive() { # node vmid age_hours [kind]
  mkdir -p "$(dumpdir "$1")"
  local f; f="$(dumpdir "$1")/vzdump-${4:-lxc}-$2-2026_12_12-02_00_00.tar.zst"
  touch -d "@$(( $(date +%s) - $3 * 3600 ))" "$f"
}
metrics() {
  export TEXTFILE_DIR="$SANDBOX/textfile" INVENTORY="$REPO_DIR/tests/fixtures/inventory-hosts.yml"
  RC=0; bash "$REPO_DIR/scripts/backup-metrics.sh" > "$SANDBOX/out.log" 2>&1 || RC=$?
}
val() { awk -v m="$1{" -v l="job=\"vzdump-$2\"" 'index($0, m) == 1 && index($0, l) {print $2}' "$SANDBOX/textfile/homelab_backup.prom"; }

test_all_expected_guests_present() {
  archive pve-a 201 2; archive pve-b 202 2; archive pve-c 203 2 qemu
  metrics
  assert_eq "$RC" 0 "exit ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(val homelab_backup_completed_guests pve-b)" 1
  assert_eq "$(val homelab_backup_success pve-b)" 1
}

test_other_vmid_does_not_count_for_a_missing_guest() {
  archive pve-a 201 2; archive pve-b 999 2; archive pve-c 203 2 qemu
  metrics
  assert_eq "$(val homelab_backup_expected_guests pve-b)" 1
  assert_eq "$(val homelab_backup_completed_guests pve-b)" 0
  assert_eq "$(val homelab_backup_success pve-b)" 0
}

test_extra_archives_do_not_inflate_completed() {
  archive pve-a 201 2; archive pve-a 998 2
  metrics
  assert_eq "$(val homelab_backup_completed_guests pve-a)" 1
  assert_eq "$(val homelab_backup_success pve-a)" 1
}
