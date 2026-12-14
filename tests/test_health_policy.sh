#!/usr/bin/env bash
# scripts/health_policy.py: LXC mount noise is skipped only inside LXCs.

failed_units() { # probe units... -> reported units
  python3 -c "import sys; sys.path.insert(0, '$REPO_DIR/scripts')
from health_policy import unexpected_failed_units
print(' '.join(unexpected_failed_units(sys.argv[1], sys.argv[2:], {'synology:pkgctl-HyperBackup-ED.service'})))" "$@"
}

test_lxc_mount_noise_is_skipped_in_lxcs_only() {
  assert_eq "$(failed_units ct103-caddy dev-mqueue.mount run-lock.mount tmp.mount run-rpc_pipefs.mount sys-kernel-debug.mount)" ""
  assert_eq "$(failed_units ct103-caddy caddy.service tmp.mount)" "caddy.service"
  # the same mount failing on a physical host is a real failure
  assert_eq "$(failed_units burndev tmp.mount run-lock.mount openipmi.service)" "tmp.mount run-lock.mount openipmi.service"
  assert_eq "$(failed_units pve-core sys-kernel-debug.mount)" "sys-kernel-debug.mount"
}

test_known_failures_are_per_host() {
  assert_eq "$(failed_units synology pkgctl-HyperBackup-ED.service)" ""
  assert_eq "$(failed_units burndev pkgctl-HyperBackup-ED.service)" "pkgctl-HyperBackup-ED.service"
}
