#!/usr/bin/env bash
# scripts/monitoring_policy.py: dashboards name only scraped targets; ICMP
# covers the inventory's always-on hosts and nothing retired.

run_policy() { # fn
  RC=0
  python3 - "$1" > "$SANDBOX/p.log" 2>&1 <<EOF || RC=$?
import json, sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from monitoring_policy import selector_violations, icmp_violations
S = '$SANDBOX'
prom = yaml.safe_load(open(S + '/prom.yml'))
if sys.argv[1] == 'sel':
    out = selector_violations({'d.json': open(S + '/d.json').read()}, prom)
else:
    out = icmp_violations(yaml.safe_load(open(S + '/hosts.yml')),
                          yaml.safe_load(open(S + '/net.yml')), prom)
print('\n'.join(out))
EOF
}

write_prom() {
  cat > "$SANDBOX/prom.yml" <<'EOF'
scrape_configs:
  - job_name: node
    static_configs: [{targets: ['node-exporter:9100']}]
  - job_name: blackbox-icmp
    static_configs: [{targets: [1.1.1.1, 10.0.0.1, 10.0.0.2, 10.0.0.9]}]
    relabel_configs:
      - {source_labels: [__param_target], target_label: instance}
  - job_name: blackbox-http
    static_configs:
      - {targets: ['http://10.0.0.1:80/ping'], labels: {module: m}}
EOF
}

panel() { # title expr
  python3 -c 'import json,sys; print(json.dumps({"panels":[{"title":sys.argv[1],"targets":[{"expr":sys.argv[2]}]}]}))' "$1" "$2" > "$SANDBOX/d.json"
}

test_scraped_selectors_pass() {
  write_prom
  panel ok 'up{job="blackbox-http", instance="http://10.0.0.1:80/ping"} or probe_success{job="blackbox-icmp", instance=~"10.0.0.[12]"} or node_load1{instance="node-exporter:9100"} or x{instance="$inst"}'
  run_policy sel
  assert_eq "$RC" 0
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_retired_instance_job_and_regex_are_flagged() {
  write_prom
  panel gpu 'probe_success{job="blackbox-http", instance="http://sonarr.lan"} or up{job="gone"} or probe_success{job="blackbox-icmp", instance=~"10.9.*"} or x{instance="nowhere:1"}'
  run_policy sel
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/p.log" 'd.json [gpu]: instance="http://sonarr.lan" is not a target of job blackbox-http'
  assert_file_contains "$SANDBOX/p.log" 'd.json [gpu]: job="gone" is not scraped'
  assert_file_contains "$SANDBOX/p.log" 'instance=~"10.9.*" matches no target'
  assert_file_contains "$SANDBOX/p.log" 'instance="nowhere:1" is not a target'
}

write_inv() { # extra yaml appended under physical_hosts
  cat > "$SANDBOX/hosts.yml" <<EOF
physical_hosts:
  - {name: a, ip: 10.0.0.1}
  - {name: tv, ip: 10.0.0.5, monitoring: {icmp: false, reason: "not always on"}}
$1
guests:
  lxc:
    - {id: 1, name: on, ip: 10.0.0.2, onboot: 1, state: running}
    - {id: 2, name: dhcp, ip: dhcp, onboot: 1, state: running}
    - {id: 3, name: off, ip: 10.0.0.7, onboot: 0, state: stopped}
EOF
  echo "vip: {address: 10.0.0.9}" > "$SANDBOX/net.yml"
}

test_icmp_coverage_matches_inventory() {
  write_prom; write_inv ""
  run_policy icmp
  assert_eq "$RC" 0
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_icmp_flags_missing_retired_and_unexplained_exemptions() {
  write_prom
  write_inv '  - {name: newbox, ip: 10.0.0.3}
  - {name: quiet, ip: 10.0.0.6, monitoring: {icmp: false}}'
  sed -i 's/10.0.0.9]/10.0.0.9, 10.0.0.5, 10.0.0.99]/' "$SANDBOX/prom.yml"
  run_policy icmp
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/p.log" "newbox (10.0.0.3) is not pinged by blackbox-icmp"
  assert_file_contains "$SANDBOX/p.log" "quiet: monitoring.icmp false needs a reason"
  assert_file_contains "$SANDBOX/p.log" "tv (10.0.0.5) is pinged but the inventory exempts it"
  assert_file_contains "$SANDBOX/p.log" "blackbox-icmp target 10.0.0.99 is not in the inventory"
  assert_file_lacks "$SANDBOX/p.log" "10.0.0.7"
  assert_file_lacks "$SANDBOX/p.log" "1.1.1.1"
}

test_old_overview_dashboard_fails_new_one_passes() {
  local m=iac/docker/kwsdisplay/monitoring
  # The old overview dashboard queried a blackbox target that was never scraped.
  cp "$REPO_DIR/$m/prometheus/prometheus.yml" "$SANDBOX/prom.yml"
  printf '%s' '{"panels": [{"title": "Jellyfin", "targets": [{"expr": "probe_success{instance=\"http://jellyfin.lan\"}"}]}]}' > "$SANDBOX/d.json"
  run_policy sel
  assert_file_contains "$SANDBOX/p.log" 'instance="http://jellyfin.lan" is not a target'
  cp "$REPO_DIR/$m/prometheus/prometheus.yml" "$SANDBOX/prom.yml"
  cp "$REPO_DIR/$m/grafana/provisioning/dashboards/homelab-overview.json" "$SANDBOX/d.json"
  run_policy sel
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_disk_missing_rule_matches_inventory_serials() {
  RC=0
  python3 - > "$SANDBOX/p.log" 2>&1 <<EOF2 || RC=$?
import sys; sys.path.insert(0, '$REPO_DIR/scripts')
from monitoring_policy import disk_rule_violations
inv = {"physical_hosts": [{"ip": "10.0.0.5", "disks": [{"serial": "A"}, {"serial": "BOOT"}]}]}
rule = lambda e: {"groups": [{"rules": [{"uid": "homelab-disk-missing", "data": [{"model": {"expr": e}}]}]}]}
a = 'absent(smartmon_device_info{instance="10.0.0.5:9100", serial_number="%s"})'
print(disk_rule_violations(inv, rule(a % "A" + " or " + a % "BOOT")))
print(disk_rule_violations(inv, rule(a % "A" + " or " + a % "OLD")))
EOF2
  assert_eq "$RC" 0
  assert_eq "$(sed -n 1p "$SANDBOX/p.log")" "[]"
  assert_file_contains "$SANDBOX/p.log" "does not watch BOOT on 10.0.0.5:9100"
  assert_file_contains "$SANDBOX/p.log" "watches OLD on 10.0.0.5:9100, not in the inventory"
}

test_rule_shape_instant_query_and_series_condition() {
  # The shape every rule had until 2026-12-14 (range query, threshold gt 0)
  # left homelab-check-failed in Error; the repo's rules must all pass.
  RC=0
  python3 - > "$SANDBOX/p.log" 2>&1 <<EOF2 || RC=$?
import subprocess, sys, yaml; sys.path.insert(0, '$REPO_DIR/scripts')
from monitoring_policy import rule_shape_violations
old = yaml.safe_load(open("$REPO_DIR/iac/docker/kwsdisplay/monitoring/grafana/provisioning/alerting/alert_rules.yml"))
# The shape every rule had before 2026-12-14: range query, threshold gt 0.
for g in old["groups"]:
    for r in g["rules"]:
        for q in r["data"]:
            if q["refId"] == "A":
                q["model"].pop("instant", None); q["model"].pop("range", None)
            else:
                q["model"] = {"refId": "B", "type": "threshold", "expression": "A",
                              "conditions": [{"evaluator": {"type": "gt", "params": [0]}}]}
print("\n".join(rule_shape_violations(old)))
print("CURRENT", rule_shape_violations(yaml.safe_load(open(
    "$REPO_DIR/iac/docker/kwsdisplay/monitoring/grafana/provisioning/alerting/alert_rules.yml"))))
EOF2
  assert_eq "$RC" 0 "$(cat "$SANDBOX/p.log")"
  assert_file_contains "$SANDBOX/p.log" "alert homelab-check-failed: query A must be instant: true, range: false"
  assert_file_contains "$SANDBOX/p.log" "alert homelab-host-down: condition B must be math"
  assert_file_contains "$SANDBOX/p.log" "CURRENT []"
}
