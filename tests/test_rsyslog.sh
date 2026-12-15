#!/usr/bin/env bash
# Central syslog: roles/rsyslog_receiver, roles/rsyslog_forwarder and
# scripts/migrate_logs_layout.py. Real rsyslogd and logrotate on loopback addresses
# (127.0.0.x stand in for senders), real roles against a sandbox. No host is contacted
# and the system rsyslog is never signalled.

RSYSLOGD=/usr/sbin/rsyslogd
LOGROTATE=/usr/sbin/logrotate
ANSIBLE="$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook"
SEND="$REPO_DIR/tests/fixtures/rsyslog_send.py"
MIGRATE="$REPO_DIR/scripts/migrate_logs_layout.py"
FIXTURE_INV="$REPO_DIR/tests/fixtures/rsyslog-inventory.yml"

free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# rs_env DIR: a sandbox copy of the receiver's world (NAS folders, sentinel, config dirs).
rs_env() {
  local_ansible_cfg
  RS="$SANDBOX/${1:-rs}"
  L="$RS/logs"
  mkdir -p "$L"/{hosts,services,other} "$RS"/{rsyslog.d,systemd,logrotate.d,spool}
  touch "$L/.nas-sentinel"
  printf 'global(workDirectory="%s/spool")\n$IncludeConfig %s/rsyslog.d/*.conf\n' "$RS" "$RS" > "$RS/rsyslog.conf"
  PORT="$(free_port)"
}

# run_play PLAYBOOK VARS_JSON [extra ansible args]: sets RC, output in $SANDBOX/out.log.
run_play() {
  local play="$1" vars="$2"
  shift 2
  printf '%s\n' "$vars" > "$SANDBOX/vars.json"
  RC=0
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/ansible-tmp" \
    "$ANSIBLE" "$REPO_DIR/tests/ansible/$play" -e "@$SANDBOX/vars.json" "$@" > "$SANDBOX/out.log" 2>&1 || RC=$?
}

receiver_vars() { # extra JSON members, e.g. ',"rsyslog_receiver_rotation":true'
  local u
  u="$(id -un)"
  printf '{"rsyslog_receiver_logs_root":"%s","rsyslog_receiver_conf_dir":"%s/rsyslog.d","rsyslog_receiver_systemd_dir":"%s/systemd","rsyslog_receiver_logrotate_dir":"%s/logrotate.d","rsyslog_receiver_validate_cmd":"%s -N1 -f %s/rsyslog.conf","rsyslog_receiver_manage_service":false,"rsyslog_receiver_port":%s,"rsyslog_receiver_inventory_file":"%s","rsyslog_receiver_owner":"%s","rsyslog_receiver_group":"%s"%s}' \
    "$L" "$RS" "$RS" "$RS" "$RSYSLOGD" "$RS" "$PORT" "${INV:-$FIXTURE_INV}" "$u" "$u" "${1:-}"
}

forwarder_vars() { # extra JSON members
  local u
  u="$(id -un)"
  printf '{"rsyslog_forwarder_conf_dir":"%s/rsyslog.d","rsyslog_forwarder_spool":"%s/spool","rsyslog_forwarder_validate_cmd":"%s -N1 -f %s/rsyslog.conf","rsyslog_forwarder_manage_service":false,"rsyslog_forwarder_inventory_file":"%s","rsyslog_forwarder_owner":"%s","rsyslog_forwarder_group":"%s"%s}' \
    "$RS" "$RS" "$RSYSLOGD" "$RS" "${INV:-$FIXTURE_INV}" "$u" "$u" "${1:-}"
}

install_receiver() { run_play rsyslog-receiver.yml "$(receiver_vars "$@")"; [ "$RC" = 0 ] || fail "receiver role: $(tail -15 "$SANDBOX/out.log")"; }

# rs_start NAME CONF PORT: a private rsyslogd; waits until PORT (UDP) is bound.
rs_start() {
  local name="$1" conf="$2" port="$3" i
  trap 'rs_kill_all; rm -rf "$SANDBOX"' EXIT
  "$RSYSLOGD" -n -f "$conf" -i "$SANDBOX/$name.pid" > "$SANDBOX/$name.out" 2>&1 &
  echo $! > "$SANDBOX/$name.pid.shell"
  for i in $(seq 50); do
    python3 -c 'import socket,sys; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", int(sys.argv[1])))' "$port" 2>/dev/null || return 0
    sleep 0.1
  done
  fail "$name did not start: $(cat "$SANDBOX/$name.out")"
}
rs_kill_all() {
  local f
  for f in "$SANDBOX"/*.pid.shell; do
    [ -e "$f" ] && kill "$(cat "$f")" 2>/dev/null || true
  done
  wait 2>/dev/null || true
}

# send SRC_IP HOSTNAME TAG [MESSAGE]
send() { python3 "$SEND" "$PORT" "$@"; }

# found TEXT: wait up to 15s for TEXT in any file under the logs tree; prints the path.
found() {
  local i hit
  for i in $(seq 150); do
    hit="$(grep -rlF -- "$1" "$L" 2>/dev/null | head -1 || true)"
    [ -n "$hit" ] && { echo "${hit#"$L"/}"; return 0; }
    sleep 0.1
  done
  return 1
}

# where TEXT EXPECTED_RELATIVE_PATH
where() { assert_eq "$(found "$1" || echo NOT-FOUND)" "$2" "'$1' filed under"; }

# receiver_up: install the receiver role into the sandbox and start rsyslogd on it.
receiver_up() { rs_env; install_receiver; rs_start recv "$RS/rsyslog.conf" "$PORT"; }

# ---------------------------------------------------------------- receiver role

test_receiver_installs_validates_and_is_idempotent() {
  rs_env
  install_receiver
  for f in rsyslog.d/10-remote-listener.conf rsyslog.d/homelab-senders.json rsyslog.d/homelab-programs.json systemd/rsyslog.service.d/homelab-nas-guard.conf; do
    [ -s "$RS/$f" ] || fail "$f not written"
  done
  [ ! -e "$RS/logrotate.d/homelab-logs" ] || fail "rotation installed while the rotation switch is off"
  [ -z "$(find "$RS/rsyslog.d" -name '*.rollback')" ] || fail "rollback copies left behind"
  run_play rsyslog-receiver.yml "$(receiver_vars)"
  assert_eq "$RC" 0 "second run"
  assert_file_contains "$SANDBOX/out.log" "changed=0"
}

test_sender_table_comes_from_the_real_inventory() {
  rs_env
  INV="$REPO_DIR/inventory/hosts.yml" install_receiver
  python3 - "$RS/rsyslog.d/homelab-senders.json" <<'PY'
import json, re, sys
t = json.load(open(sys.argv[1]))["table"]
ips = [e["index"] for e in t]
names = {e["value"]: e["index"] for e in t}
assert len(ips) == len(set(ips)), "duplicate address"
assert all(re.fullmatch(r"[0-9]+(\.[0-9]+){3}", i) for i in ips), "a non-IPv4 address (dhcp) got in"
assert all(re.fullmatch(r"[a-z0-9][a-z0-9-]*", n) for n in names), names
assert names["burndev"] == "192.168.1.50" and names["opnsense"] == "192.168.1.1", names
assert "caddy" not in names and "caddy-101" in names and "caddy-103" in names, "duplicate guest name not split by id"
PY
}

test_receiver_refuses_an_unprepared_nas_path() {
  rs_env
  rm "$L/.nas-sentinel"
  run_play rsyslog-receiver.yml "$(receiver_vars)"
  [ "$RC" != 0 ] || fail "ran without the sentinel"
  assert_file_contains "$SANDBOX/out.log" "Prepare the NAS path first"
  [ -z "$(ls -A "$RS/rsyslog.d")" ] || fail "changed configuration although the path is not prepared"
  touch "$L/.nas-sentinel"
  rmdir "$L/services"
  run_play rsyslog-receiver.yml "$(receiver_vars)"
  [ "$RC" != 0 ] || fail "ran with a folder missing"
  [ -z "$(ls -A "$RS/rsyslog.d")" ] || fail "changed configuration although a folder is missing"
}

test_rejected_configuration_is_rolled_back() {
  rs_env
  echo "OLD LISTENER" > "$RS/rsyslog.d/10-remote-listener.conf"
  run_play rsyslog-receiver.yml "$(receiver_vars ',"rsyslog_receiver_validate_cmd":"/bin/false"')"
  [ "$RC" != 0 ] || fail "accepted a configuration that failed validation"
  assert_eq "$(cat "$RS/rsyslog.d/10-remote-listener.conf")" "OLD LISTENER"
  [ ! -e "$RS/rsyslog.d/homelab-senders.json" ] || fail "new lookup table left behind"
  [ ! -e "$RS/rsyslog.d/homelab-programs.json" ] || fail "new lookup table left behind"
  [ -z "$(find "$RS/rsyslog.d" -name '*.rollback')" ] || fail "rollback copies left behind"
  [ ! -e "$RS/systemd/rsyslog.service.d/homelab-nas-guard.conf" ] || fail "drop-in installed after a rejected configuration"
}

test_receiver_start_is_guarded_by_the_sentinel() {
  rs_env
  install_receiver
  local line cmd
  line="$(grep '^ExecStartPre=' "$RS/systemd/rsyslog.service.d/homelab-nas-guard.conf")"
  cmd="${line#ExecStartPre=}"
  bash -c "${cmd/\/usr\/bin\/test/test}" || fail "guard fails with the sentinel present: $cmd"
  rm "$L/.nas-sentinel"
  ! bash -c "${cmd/\/usr\/bin\/test/test}" || fail "guard passes without the sentinel (an unmounted path)"
}

# ----------------------------------------------------------------- classification

test_known_host_is_filed_under_hosts() {
  receiver_up
  send 127.0.0.1 testhost "sshd[1]" known-host-sshd
  where known-host-sshd hosts/testhost/sshd.log
}

test_service_is_filed_under_services() {
  receiver_up
  send 127.0.0.1 testhost "ollama[2]" known-service-ollama
  where known-service-ollama services/ollama/testhost.log
}

test_traffic_noise_is_filed_under_other() {
  receiver_up
  send 127.0.0.1 testhost "filterlog[3]" noise-filterlog
  where noise-filterlog other/testhost/filterlog.log
}

test_unknown_sender_is_filed_under_other_unknown_ip() {
  receiver_up
  send 127.0.0.2 testhost "ollama[4]" unknown-sender-ip
  where unknown-sender-ip other/unknown-127.0.0.2/ollama.log
}

test_spoofed_hostname_cannot_choose_the_folder() {
  receiver_up
  send 127.0.0.1 operations "sshd[5]" spoofed-hostname
  where spoofed-hostname hosts/testhost/sshd.log
  assert_file_contains "$L/hosts/testhost/sshd.log" " operations 127.0.0.1 sshd[5]"
  [ ! -e "$L/hosts/operations" ] || fail "a sender filed its logs under another host's name"
}

test_duplicate_guest_name_is_split_by_id() {
  receiver_up
  send 127.0.0.3 twin "sshd[6]" twin-one
  send 127.0.0.4 twin "sshd[7]" twin-two
  where twin-one hosts/twin-201/sshd.log
  where twin-two hosts/twin-202/sshd.log
}

test_program_names_cannot_leave_the_tree() {
  receiver_up
  send 127.0.0.1 testhost "../../etc/passwd[8]" traversal-one
  send 127.0.0.1 testhost "..[9]" traversal-two
  send 127.0.0.1 testhost "/abs/olute[10]" traversal-three
  where traversal-one hosts/testhost/unknown-program.log
  where traversal-two hosts/testhost/unknown-program.log
  where traversal-three hosts/testhost/unknown-program.log
  [ -z "$(find "$SANDBOX" \( -name passwd -o -name 'passwd.log' -o -name etc \) -not -path '*/bin/*' | head -1)" ] || fail "wrote outside the log tree"
  [ "$(find "$L" -type f -not -name '.nas-sentinel' | wc -l)" = 1 ] || fail "unexpected files: $(find "$L" -type f)"
}

test_empty_program_name_gets_a_fallback_file() {
  receiver_up
  send 127.0.0.1 testhost "" empty-program
  where empty-program hosts/testhost/unknown-program.log
}

test_addons_hassio_and_ansible_names_are_normalised() {
  receiver_up
  send 127.0.0.1 testhost "app_5c53de3b_esphome[11]" addon-esphome
  send 127.0.0.1 testhost "app_core_ssh[12]" addon-ssh
  send 127.0.0.1 testhost "hassio_dns[13]" hassio-dns
  send 127.0.0.1 testhost "ansible-ansible.builtin.stat[14]" ansible-stat
  send 127.0.0.1 testhost "ansible-ansible.legacy.copy[15]" ansible-copy
  send 127.0.0.1 testhost "(corosync)[16]" paren-corosync
  send 127.0.0.1 testhost "app_x_..[17]" addon-dots
  where addon-esphome services/esphome/testhost.log
  where addon-ssh services/ssh/testhost.log
  where hassio-dns services/hassio_dns/testhost.log
  where ansible-stat hosts/testhost/ansible.log
  where ansible-copy hosts/testhost/ansible.log
  where paren-corosync services/corosync/testhost.log
  [ -z "$(find "$L/services" -maxdepth 1 -name '.*' -not -name . | head -1)" ] || fail "hidden service folder"
}

# ------------------------------------------------------------------- forwarder

test_forwarder_replaces_the_hand_made_files_and_is_idempotent() {
  rs_env
  echo '*.* @@192.168.1.65:514' > "$RS/rsyslog.d/60-forward.conf"
  echo '*.* @@192.168.1.168:1514' > "$RS/rsyslog.d/65-forward-loki.conf"
  run_play rsyslog-forwarder.yml "$(forwarder_vars)"
  assert_eq "$RC" 0 "$(tail -15 "$SANDBOX/out.log")"
  f="$RS/rsyslog.d/60-homelab-forward.conf"
  assert_file_contains "$f" 'target="127.0.0.5" port="514"'
  assert_file_contains "$f" 'target="127.0.0.6" port="1514"'
  assert_file_contains "$f" 'queue.maxDiskSpace="256m"'
  assert_file_contains "$f" 'queue.saveOnShutdown="on"'
  assert_file_contains "$f" 'action.resumeRetryCount="-1"'
  assert_eq "$(grep -c 'queue.filename' "$f")" 2
  [ ! -e "$RS/rsyslog.d/60-forward.conf" ] && [ ! -e "$RS/rsyslog.d/65-forward-loki.conf" ] || fail "old forward files still active (everything would be sent twice)"
  assert_eq "$(cat "$RS/rsyslog.d/60-forward.conf.replaced")" '*.* @@192.168.1.65:514'
  assert_eq "$(cat "$RS/rsyslog.d/65-forward-loki.conf.replaced")" '*.* @@192.168.1.168:1514'
  run_play rsyslog-forwarder.yml "$(forwarder_vars)"
  assert_eq "$RC" 0 "second run"
  assert_file_contains "$SANDBOX/out.log" "changed=0"
}

test_rejected_forwarder_configuration_is_rolled_back() {
  rs_env
  echo '*.* @@192.168.1.65:514' > "$RS/rsyslog.d/60-forward.conf"
  run_play rsyslog-forwarder.yml "$(forwarder_vars ',"rsyslog_forwarder_validate_cmd":"/bin/false"')"
  [ "$RC" != 0 ] || fail "accepted a configuration that failed validation"
  assert_eq "$(cat "$RS/rsyslog.d/60-forward.conf")" '*.* @@192.168.1.65:514'
  [ ! -e "$RS/rsyslog.d/60-homelab-forward.conf" ] || fail "new forward file left behind"
  [ -z "$(find "$RS/rsyslog.d" -name '*.rollback')" ] || fail "rollback copies left behind"
}

test_forwarder_queues_while_the_receiver_is_down_and_drains_after() {
  rs_env fw
  local fwport sendport
  RECV_PORT="$PORT"
  sendport="$(free_port)"
  run_play rsyslog-forwarder.yml "$(forwarder_vars ",\"rsyslog_forwarder_receiver_port\":$RECV_PORT,\"rsyslog_forwarder_resume_interval\":1")"
  assert_eq "$RC" 0 "$(tail -15 "$SANDBOX/out.log")"
  printf 'global(workDirectory="%s/spool")\nmodule(load="imudp")\ninput(type="imudp" port="%s")\n$IncludeConfig %s/rsyslog.d/*.conf\n' "$RS" "$sendport" "$RS" > "$RS/rsyslog.conf"
  rs_start sender "$RS/rsyslog.conf" "$sendport"
  PORT="$sendport" send 127.0.0.1 testhost "sshd[20]" queued-while-down
  sleep 2
  # The receiver is up from here, on the port the forwarder was told to use.
  local recv="$SANDBOX/recvenv"
  mkdir -p "$recv/logs"/{hosts,services,other} "$recv"/{rsyslog.d,systemd,logrotate.d,spool}
  touch "$recv/logs/.nas-sentinel"
  printf 'global(workDirectory="%s/spool")\n$IncludeConfig %s/rsyslog.d/*.conf\n' "$recv" "$recv" > "$recv/rsyslog.conf"
  RS="$recv" L="$recv/logs" PORT="$RECV_PORT" install_receiver
  [ -z "$(grep -rlF queued-while-down "$recv/logs" 2>/dev/null)" ] || fail "delivered while the receiver was down?"
  RS="$recv" L="$recv/logs" rs_start recv "$recv/rsyslog.conf" "$RECV_PORT"
  L="$recv/logs" where queued-while-down hosts/testhost/sshd.log
}

# -------------------------------------------------------------------- rotation

test_rotation_keeps_the_receiver_writing_to_the_active_file() {
  rs_env
  printf '#!/bin/sh\nkill -HUP "$(cat %s/recv.pid.shell)"\n' "$SANDBOX" > "$SANDBOX/hup.sh"
  chmod +x "$SANDBOX/hup.sh"
  install_receiver ",\"rsyslog_receiver_rotation\":true,\"rsyslog_receiver_rotate_cmd\":\"$SANDBOX/hup.sh\""
  assert_file_contains "$RS/logrotate.d/homelab-logs" "maxage 30"
  assert_file_contains "$RS/logrotate.d/homelab-logs" "$L/other/*/*.log"
  rs_start recv "$RS/rsyslog.conf" "$PORT"
  send 127.0.0.1 testhost "sshd[30]" before-rotation
  where before-rotation hosts/testhost/sshd.log
  "$LOGROTATE" -v -f -s "$RS/logrotate.state" "$RS/logrotate.d/homelab-logs" > "$SANDBOX/lr.log" 2>&1 || fail "logrotate: $(cat "$SANDBOX/lr.log")"
  assert_file_lacks "$SANDBOX/lr.log" "insecure"
  [ -s "$L/hosts/testhost/sshd.log.1" ] || fail "nothing rotated: $(cat "$SANDBOX/lr.log")"
  send 127.0.0.1 testhost "sshd[31]" after-rotation
  where after-rotation hosts/testhost/sshd.log
  assert_file_contains "$L/hosts/testhost/sshd.log.1" before-rotation
  assert_file_lacks "$L/hosts/testhost/sshd.log" before-rotation
}

# ------------------------------------------------------------------- migration

mig_rules() {
  python3 -c 'import base64, json; print(base64.b64encode(json.dumps({"senders": ["burndev", "opnsense", "homeassistant"], "services": ["ollama", "unifi-os"], "noise": ["filterlog"], "nas_source_prefix": "192.168.1.11:"}).encode()).decode())'
}

mig() { # ACTION [args]: sets RC, output in $SANDBOX/mig.log
  local action="$1"
  shift
  RC=0
  python3 "$MIGRATE" "$action" --logs "$ML" --rules-b64 "$(mig_rules)" --no-mount-check "$@" > "$SANDBOX/mig.log" 2>&1 || RC=$?
}

mig_tree() {
  ML="$SANDBOX/mig"
  mkdir -p "$ML"/{hosts,services,other} "$ML/rsyslog"/{burndev,opnsense,OPNsense.lan,homeassistant,2def5327f6b7,legacy/proxmox1}
  touch "$ML/.nas-sentinel"
  local d="$ML/rsyslog"
  echo "sshd current" > "$d/burndev/sshd.log"
  echo "sshd rotated" > "$d/burndev/sshd.log.1"
  echo "ollama" > "$d/burndev/ollama.log"
  echo "ansible stat" > "$d/burndev/ansible-ansible.builtin.stat.log"
  echo "ansible copy" > "$d/burndev/ansible-ansible.legacy.copy.log"
  echo "paren" > "$d/burndev/(corosync).log"
  echo "filterlog new" > "$d/OPNsense.lan/filterlog.log"
  echo "filterlog old name" > "$d/opnsense/filterlog.log"
  echo "empty program" > "$d/OPNsense.lan/.log"
  echo "addon" > "$d/homeassistant/app_5c53de3b_esphome.log"
  echo "cef" > "$d/2def5327f6b7/CEF.log"
  echo "legacy" > "$d/legacy/proxmox1/sshd.log"
  echo "not a log" > "$d/burndev/README"
  gzip -c <<< "rotated gz" > "$d/burndev/sshd.log.2.gz"
}

mig_digest() { # content only, names ignored
  find "$ML" -type f ! -name '.migration*' ! -name .nas-sentinel -exec sha256sum {} + | awk '{print $1}' | sort | md5sum
}

test_migration_plan_changes_nothing_and_reports_collisions() {
  mig_tree
  find "$ML" | sort > "$SANDBOX/before.txt"
  mig plan
  assert_eq "$RC" 0 "$(cat "$SANDBOX/mig.log")"
  find "$ML" | sort > "$SANDBOX/after.txt"
  cmp -s "$SANDBOX/before.txt" "$SANDBOX/after.txt" || fail "plan changed the tree"
  assert_file_contains "$SANDBOX/mig.log" "plan only: nothing was moved"
  assert_file_contains "$SANDBOX/mig.log" "collide"
  assert_file_contains "$SANDBOX/mig.log" "unknown-2def5327f6b7"
  assert_file_contains "$SANDBOX/mig.log" "unknown-legacy-proxmox1"
  assert_file_contains "$SANDBOX/mig.log" "rsyslog/burndev/README"
  assert_file_contains "$SANDBOX/mig.log" "rotated files"
}

test_migration_moves_files_without_losing_or_overwriting_any() {
  mig_tree
  echo "live file written by the new receiver" > "$ML/hosts/.placeholder"
  mkdir -p "$ML/hosts/burndev"
  mv "$ML/hosts/.placeholder" "$ML/hosts/burndev/sshd.log"
  local before live
  before="$(mig_digest)"
  live="$(sha256sum "$ML/hosts/burndev/sshd.log")"
  mig apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/mig.log")"
  assert_eq "$(mig_digest)" "$before" "content before/after"
  assert_eq "$(sha256sum "$ML/hosts/burndev/sshd.log")" "$live" "the live file"
  [ -f "$ML/hosts/burndev/sshd.log.pre-split.burndev_sshd.log" ] || fail "old sshd.log not kept beside the live file: $(find "$ML/hosts")"
  [ -f "$ML/hosts/burndev/sshd.log.1" ] && [ -f "$ML/hosts/burndev/sshd.log.2.gz" ] || fail "rotated files not in the new tree"
  [ -f "$ML/services/ollama/burndev.log" ] || fail "service not filed under services/"
  [ -f "$ML/services/esphome/homeassistant.log" ] || fail "add-on not filed under its name"
  [ -f "$ML/hosts/burndev/corosync.log" ] || fail "(corosync) not normalised to corosync"
  [ -f "$ML/other/opnsense/filterlog.log.pre-split.OPNsense.lan_filterlog.log" ] || fail "OPNsense.lan not merged into opnsense: $(find "$ML/other")"
  [ -f "$ML/other/opnsense/filterlog.log.pre-split.opnsense_filterlog.log" ] || fail "legacy opnsense not kept"
  [ -f "$ML/hosts/opnsense/unknown-program.log" ] || fail "empty program not filed as unknown-program"
  [ -f "$ML/other/unknown-2def5327f6b7/CEF.log" ] || fail "unknown sender not filed under other/unknown-*"
  [ -f "$ML/other/unknown-legacy-proxmox1/sshd.log" ] || fail "legacy sender not kept apart"
  [ -f "$ML/rsyslog/burndev/README" ] || fail "a non-log file was moved"
  [ "$(find "$ML/rsyslog" -type f | wc -l)" = 1 ] || fail "old tree still holds logs: $(find "$ML/rsyslog" -type f)"
  assert_eq "$(wc -l < "$ML/other/.migration-manifest.jsonl")" 13
}

test_migration_can_be_repeated_without_changes() {
  mig_tree
  mig apply
  assert_eq "$RC" 0
  find "$ML" ! -name '.migration*' | sort > "$SANDBOX/first.txt"
  local manifest
  manifest="$(md5sum < "$ML/other/.migration-manifest.jsonl")"
  mig apply
  assert_eq "$RC" 0 "$(cat "$SANDBOX/mig.log")"
  assert_file_contains "$SANDBOX/mig.log" "moved 0 of 0"
  find "$ML" ! -name '.migration*' | sort > "$SANDBOX/second.txt"
  cmp -s "$SANDBOX/first.txt" "$SANDBOX/second.txt" || fail "second run changed the tree"
  assert_eq "$(md5sum < "$ML/other/.migration-manifest.jsonl")" "$manifest" "manifest"
}

test_migration_undo_restores_unchanged_files_and_leaves_changed_ones() {
  mig_tree
  find "$ML/rsyslog" -type f | sort > "$SANDBOX/orig.txt"
  mig apply
  assert_eq "$RC" 0
  echo "appended after the move" >> "$ML/hosts/burndev/sshd.log.1"
  local after_append
  after_append="$(mig_digest)"
  mig undo
  assert_eq "$RC" 1 "undo must report the file it left alone"
  assert_file_contains "$SANDBOX/mig.log" "left alone"
  [ -f "$ML/hosts/burndev/sshd.log.1" ] || fail "the changed file was moved back over its later content"
  grep -q 'appended after the move' "$ML/hosts/burndev/sshd.log.1" || fail "changed file lost its content"
  find "$ML/rsyslog" -type f | sort > "$SANDBOX/restored.txt"
  grep -vxF "$ML/rsyslog/burndev/sshd.log.1" "$SANDBOX/orig.txt" > "$SANDBOX/expected.txt"
  grep -vxF "$ML/rsyslog/burndev/sshd.log.1" "$SANDBOX/restored.txt" > "$SANDBOX/actual.txt"
  cmp -s "$SANDBOX/expected.txt" "$SANDBOX/actual.txt" || fail "undo did not restore the original paths: $(diff "$SANDBOX/expected.txt" "$SANDBOX/actual.txt")"
  [ "$(wc -l < "$ML/other/.migration-manifest.jsonl")" = 1 ] || fail "manifest should keep only the entry left alone"
  assert_eq "$(mig_digest)" "$after_append" "content after undo"
}

test_migration_apply_and_undo_refuse_without_the_nas_sentinel() {
  mig_tree
  rm "$ML/.nas-sentinel"
  mig plan
  assert_eq "$RC" 0 "plan is read-only and may run without it"
  mig apply
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/mig.log" "not the prepared NAS log path"
  [ -f "$ML/rsyslog/burndev/sshd.log" ] || fail "moved a file without the sentinel"
  mig undo
  assert_eq "$RC" 1
}

test_migration_refuses_a_path_that_is_not_the_nas_mount() {
  mig_tree
  RC=0
  python3 "$MIGRATE" apply --logs "$ML" --rules-b64 "$(mig_rules)" > "$SANDBOX/mig.log" 2>&1 || RC=$?
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/mig.log" "is not on the NAS export"
  [ -f "$ML/rsyslog/burndev/sshd.log" ] || fail "moved a file on a path that is not the NAS"
}
