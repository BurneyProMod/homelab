#!/usr/bin/env bash
# iac/ansible/files/proxmox/homelab-guest-autostart with fake pct/qm.

AS="$REPO_DIR/iac/ansible/files/proxmox/homelab-guest-autostart"

as_setup() {
  local b="$SANDBOX/bin" f
  rm -f "$b/pct" "$b/qm"
  for f in pct qm; do
    cat > "$b/$f" <<'SH'
#!/bin/bash
tool=$(basename "$0")
echo "$tool $*" >> "$FAKE_LOG"
case "$1" in
  list) [ -e "$SANDBOX/fail-$tool-list" ] && exit 1; cat "$SANDBOX/$tool.list" ;;
  config) [ -e "$SANDBOX/fail-config-$2" ] && exit 1; cat "$SANDBOX/conf/$2" ;;
  start) [ -e "$SANDBOX/fail-start-$2" ] && exit 1; exit 0 ;;
esac
SH
    chmod +x "$b/$f"
  done
  printf '#!/bin/bash\necho "logger $*" >> "$FAKE_LOG"\n' > "$b/logger"
  printf '#!/bin/bash\n[ -e "$SANDBOX/vzdump-running" ]\n' > "$b/pgrep"
  printf '#!/bin/bash\necho pve-test\n' > "$b/hostname"
  chmod +x "$b/logger" "$b/pgrep" "$b/hostname"
  mkdir -p "$SANDBOX/pve/ha" "$SANDBOX/prom" "$SANDBOX/conf"
  touch "$SANDBOX/pve/.members"
  echo "100.00 200.00" > "$SANDBOX/uptime"
  printf 'VMID       Status     Lock         Name\n101        stopped                 ct-a\n102        stopped    backup       ct-locked\n103        running                 ct-up\n' > "$SANDBOX/pct.list"
  printf '      VMID NAME                 STATUS     MEM(MiB)   BOOTDISK(GiB) PID\n       120 vm-a                 stopped    1024              10.00 0\n' > "$SANDBOX/qm.list"
  printf 'onboot: 1\n' > "$SANDBOX/conf/101"
  printf 'onboot: 1\nlock: backup\n' > "$SANDBOX/conf/102"
  printf 'onboot: 1\n' > "$SANDBOX/conf/103"
  printf 'onboot: 1\nlock: migrate\n' > "$SANDBOX/conf/120"
  export AUTOSTART_PVE_DIR="$SANDBOX/pve" AUTOSTART_PROM_DIR="$SANDBOX/prom" \
    AUTOSTART_UPTIME_FILE="$SANDBOX/uptime" AUTOSTART_IGNORE="$SANDBOX/ignore"
}
run_as() { RC=0; bash "$AS" "$@" > "$SANDBOX/as.log" 2>&1 || RC=$?; }
PROM() { echo "$SANDBOX/prom/homelab_autostart.prom"; }

test_starts_only_unlocked_stopped_onboot_guests() {
  as_setup
  run_as
  assert_eq "$RC" 0 "$(cat "$SANDBOX/as.log")"
  assert_eq "$(grep -E ' start ' "$FAKE_LOG")" "pct start 101"
  assert_file_contains "$FAKE_LOG" "lxc 102 (ct-locked) stopped with onboot=1; not starting: locked (backup)"
  assert_file_contains "$FAKE_LOG" "qemu 120 (vm-a) stopped with onboot=1; not starting: locked (migrate)"
}

test_unknown_argument_is_rejected() {
  as_setup
  for a in --dryrun -n "--dry-run extra"; do
    # shellcheck disable=SC2086
    run_as $a
    assert_eq "$RC" 2 "arg $a"
  done
  assert_eq "$(count_calls ' start ')" 0
  assert_eq "$(count_calls 'pct list')" 0
}

test_pmxcfs_missing_starts_nothing() {
  as_setup
  rm "$SANDBOX/pve/.members"
  run_as
  assert_eq "$RC" 3
  assert_eq "$(count_calls ' start ')" 0
  assert_file_contains "$(PROM)" 'homelab_guest_autostart_state_unknown{node="pve-test"} 1'
}

test_unreadable_ha_config_starts_nothing() {
  as_setup
  echo "ct: 101" > "$SANDBOX/pve/ha/resources.cfg"; chmod 000 "$SANDBOX/pve/ha/resources.cfg"
  if [ -r "$SANDBOX/pve/ha/resources.cfg" ]; then return 0; fi   # running as root
  run_as
  assert_eq "$RC" 3
  assert_eq "$(count_calls ' start ')" 0
}

test_ha_and_ignored_guests_are_skipped() {
  as_setup
  echo "ct: 101" > "$SANDBOX/pve/ha/resources.cfg"
  run_as
  assert_eq "$(count_calls ' start ')" 0
  assert_file_contains "$FAKE_LOG" "not starting: HA-managed"
  rm "$SANDBOX/pve/ha/resources.cfg"; echo 101 > "$SANDBOX/ignore"; : > "$FAKE_LOG"
  run_as
  assert_eq "$(count_calls ' start ')" 0
}

test_failed_guest_list_starts_nothing() {
  as_setup
  touch "$SANDBOX/fail-qm-list"
  run_as
  assert_eq "$RC" 3
  assert_eq "$(count_calls ' start ')" 0
}

test_unreadable_guest_config_is_counted_not_started() {
  as_setup
  touch "$SANDBOX/fail-config-101"
  run_as
  assert_eq "$RC" 1
  assert_eq "$(count_calls ' start ')" 0
  assert_file_contains "$(PROM)" 'homelab_guest_autostart_failed{node="pve-test"} 1'
}

test_outside_window_and_vzdump_only_report() {
  as_setup
  echo "99999.0 1" > "$SANDBOX/uptime"
  run_as
  assert_eq "$(count_calls ' start ')" 0
  echo "10.0 1" > "$SANDBOX/uptime"; touch "$SANDBOX/vzdump-running"
  run_as
  assert_eq "$(count_calls ' start ')" 0
}

test_dry_run_starts_and_writes_nothing() {
  as_setup
  run_as --dry-run
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/as.log" "would start lxc 101 (ct-a)"
  assert_eq "$(count_calls ' start ')" 0
  [ ! -e "$(PROM)" ] || fail "dry run wrote metrics"
}

test_metrics_have_help_and_type_for_every_family() {
  as_setup
  run_as
  python3 - "$(PROM)" <<'PY' || fail "metrics: $(cat "$(PROM)")"
import re, sys
lines = open(sys.argv[1]).read().splitlines()
help_ = {l.split()[2] for l in lines if l.startswith("# HELP")}
type_ = {l.split()[2] for l in lines if l.startswith("# TYPE")}
fams = {re.match(r"[a-z_]+", l).group(0) for l in lines if l and not l.startswith("#")}
sys.exit(0 if fams and fams <= help_ and fams <= type_ else 1)
PY
  [ -z "$(find "$SANDBOX/prom" -name '.homelab_autostart.*')" ] || fail "temp file left"
}

test_missing_metrics_dir_is_an_error() {
  as_setup
  rmdir "$SANDBOX/prom"
  run_as
  assert_eq "$RC" 1
  assert_file_contains "$FAKE_LOG" "metrics directory $SANDBOX/prom missing or not writable"
  assert_eq "$(count_calls 'pct start 101')" 1
}
