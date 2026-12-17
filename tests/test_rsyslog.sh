#!/usr/bin/env bash
# Central syslog (roles/rsyslog_receiver, roles/rsyslog_forwarder): real rsyslogd and
# logrotate on loopback addresses (127.0.0.x stand in for senders). No host is contacted
# and the system rsyslog is never signalled. What the Ansible tasks do on a host
# (install, validate, restore) is checked by hand with --check --diff, not here.

RSYSLOGD=/usr/sbin/rsyslogd
ANSIBLE="$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook"
ROLES="$REPO_DIR/iac/ansible/roles"
FIXTURE_INV="$REPO_DIR/tests/fixtures/rsyslog-inventory.yml"

# render ROLE TEMPLATE DEST 'JSON vars': render a role template with its real defaults.
render() {
  local_ansible_cfg
  cat > "$SANDBOX/render.yml" <<'PLAY'
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.template: {src: "{{ tpl }}", dest: "{{ out }}"}
PLAY
  printf '%s\n' "$4" > "$SANDBOX/render-vars.json"
  ANSIBLE_CONFIG="$SANDBOX/ansible.cfg" ANSIBLE_LOCAL_TEMP="$SANDBOX/ansible-tmp" \
    "$ANSIBLE" "$SANDBOX/render.yml" -e "@$ROLES/$1/defaults/main.yml" -e "@$SANDBOX/render-vars.json" \
    -e "tpl=$ROLES/$1/templates/$2 out=$3" > "$SANDBOX/render.log" 2>&1 \
    || fail "render $2: $(tail -15 "$SANDBOX/render.log")"
}

# main_conf CONF...: a minimal /etc/rsyslog.conf that includes the given files.
main_conf() {
  mkdir -p "$SANDBOX/spool"
  printf 'global(workDirectory="%s/spool")\n' "$SANDBOX" > "$SANDBOX/rsyslog.conf"
  local f
  for f in "$@"; do printf 'include(file="%s")\n' "$f" >> "$SANDBOX/rsyslog.conf"; done
}

test_receiver_config_from_the_real_inventory_is_accepted_by_rsyslog() {
  render rsyslog_receiver listener.conf.j2 "$SANDBOX/10-remote-listener.conf" \
    "{\"rsyslog_receiver_inventory_file\":\"$REPO_DIR/inventory/hosts.yml\",\"rsyslog_receiver_logs_root\":\"$SANDBOX/logs\"}"
  main_conf "$SANDBOX/10-remote-listener.conf"
  "$RSYSLOGD" -N1 -f "$SANDBOX/rsyslog.conf" > "$SANDBOX/n1.log" 2>&1 || fail "rsyslogd -N1: $(cat "$SANDBOX/n1.log")"
  local c="$SANDBOX/10-remote-listener.conf"
  assert_file_contains "$c" 'if $fromhost-ip == "192.168.1.50" then { set $!sender = "burndev"; }'
  assert_file_contains "$c" '"caddy-101"'
  assert_file_contains "$c" '"caddy-103"'
  assert_file_contains "$c" '"identity-110"'
  assert_file_lacks "$c" '"caddy";'
  assert_eq "$(grep -c 'if \$fromhost-ip == "' "$c")" "$(grep -cE 'fromhost-ip == "[0-9]+(\.[0-9]+){3}"' "$c")" "non-IPv4 sender addresses"
  # one IP, one name
  assert_eq "$(grep -o 'fromhost-ip == "[0-9.]*"' "$c" | sort | uniq -d | wc -l)" 0 "duplicate sender addresses"
}

test_receiver_files_each_kind_of_message_where_expected() {
  local port i
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  mkdir -p "$SANDBOX/logs"
  render rsyslog_receiver listener.conf.j2 "$SANDBOX/10-remote-listener.conf" \
    "{\"rsyslog_receiver_inventory_file\":\"$FIXTURE_INV\",\"rsyslog_receiver_logs_root\":\"$SANDBOX/logs\",\"rsyslog_receiver_port\":$port}"
  main_conf "$SANDBOX/10-remote-listener.conf"
  "$RSYSLOGD" -n -f "$SANDBOX/rsyslog.conf" -i "$SANDBOX/rsyslogd.pid" > "$SANDBOX/rsyslogd.out" 2>&1 &
  RSYSLOGD_PID=$!
  trap 'kill "$RSYSLOGD_PID" 2>/dev/null; rm -rf "$SANDBOX"' EXIT
  for i in $(seq 50); do
    python3 -c 'import socket,sys; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", int(sys.argv[1])))' "$port" 2>/dev/null || break
    sleep 0.1
  done

  # send SRC_IP "<raw syslog line>": UDP from that source address
  send() {
    python3 - "$port" "$1" "$2" <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind((sys.argv[2], 0))
s.sendto(sys.argv[3].encode(), ("127.0.0.1", int(sys.argv[1])))
PY
  }
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost sshd[1]: M-host'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost ollama[1]: M-service'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost filterlog[1]: M-noise'
  send 127.0.0.1 '<14>Dec 15 10:00:00 twin sudo[1]: M-spoof'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost ../../escape[1]: M-traversal'
  send 127.0.0.1 '<14>1 2026-12-15T10:00:00Z testhost - 1 - - M-noprogram'
  send 127.0.0.2 '<14>Dec 15 10:00:00 stranger sshd[1]: M-unknown'
  send 127.0.0.3 '<14>Dec 15 10:00:00 twin sshd[1]: M-twin'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost app_a1b2c3d4_zigbee2mqtt[1]: M-addon'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost container_tasks-md[1]: M-container'
  send 127.0.0.1 '<14>Dec 15 10:00:00 testhost container_actual_server[1]: M-container-underscore'

  local out="$SANDBOX/logs"
  for i in $(seq 150); do
    [ "$(grep -rl 'M-' "$out" 2>/dev/null | wc -l)" -ge 10 ] && break
    sleep 0.1
  done
  where() { assert_file_contains "$out/$1" "$2"; }
  where hosts/testhost/sshd.log M-host
  where services/ollama/testhost.log M-service
  where other/testhost/filterlog.log M-noise
  where hosts/testhost/sudo.log M-spoof            # sender's own hostname "twin" is ignored
  where hosts/testhost/unknown-program.log M-traversal   # program ".." has no safe name
  where hosts/testhost/unknown-program.log M-noprogram
  where other/unknown-127.0.0.2/sshd.log M-unknown
  where hosts/twin-201/sshd.log M-twin
  where services/zigbee2mqtt/testhost.log M-addon
  where services/tasks-md/testhost.log M-container
  where services/actual_server/testhost.log M-container-underscore
  [ -z "$(find "$SANDBOX" -name 'escape*' -not -path "$out/*")" ] || fail "a file escaped the logs tree"
  assert_eq "$(find "$out" -type f | wc -l)" 10 "files written"
}

test_forwarder_config_has_bounded_queues_and_is_accepted_by_rsyslog() {
  local c="$SANDBOX/60-homelab-forward.conf"
  render rsyslog_forwarder 60-homelab-forward.conf.j2 "$c" \
    "{\"rsyslog_forwarder_spool\":\"$SANDBOX/spool\",\"rsyslog_forwarder_targets\":[{\"name\":\"nas\",\"label\":\"a\",\"host\":\"127.0.0.1\",\"port\":514},{\"name\":\"loki\",\"label\":\"b\",\"host\":\"127.0.0.1\",\"port\":1514}]}"
  main_conf "$c"
  "$RSYSLOGD" -N1 -f "$SANDBOX/rsyslog.conf" > "$SANDBOX/n1.log" 2>&1 || fail "rsyslogd -N1: $(cat "$SANDBOX/n1.log")"
  assert_eq "$(grep -c 'type="omfwd"' "$c")" 2 "destinations"
  for opt in 'queue.maxDiskSpace="256m"' 'queue.saveOnShutdown="on"' 'queue.timeoutEnqueue="0"' 'action.resumeRetryCount="-1"' 'port="1514"'; do
    assert_eq "$(grep -c -F "$opt" "$c")" "$([ "$opt" = 'port="1514"' ] && echo 1 || echo 2)" "$opt"
  done
}

test_logrotate_config_covers_the_three_folders_and_not_the_old_tree() {
  local l="$SANDBOX/logs"
  mkdir -p "$l/hosts/h" "$l/services/s" "$l/other/o" "$l/rsyslog/old"
  for f in hosts/h/a.log services/s/b.log other/o/c.log rsyslog/old/d.log; do echo x > "$l/$f"; done
  render rsyslog_receiver logrotate.j2 "$SANDBOX/homelab-logs" "{\"rsyslog_receiver_logs_root\":\"$l\"}"
  echo "logrotate state -- version 2" > "$SANDBOX/lr.state"
  /usr/sbin/logrotate -d -f -s "$SANDBOX/lr.state" "$SANDBOX/homelab-logs" > "$SANDBOX/lr.log" 2>&1 || fail "logrotate: $(cat "$SANDBOX/lr.log")"
  for f in hosts/h/a.log services/s/b.log other/o/c.log; do assert_file_contains "$SANDBOX/lr.log" "considering log $l/$f"; done
  assert_file_lacks "$SANDBOX/lr.log" "$l/rsyslog/old/d.log"
  assert_file_contains "$SANDBOX/lr.log" "30 rotations"
}
