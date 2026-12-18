#!/usr/bin/env bash
# scripts/inventory_policy.py: semantic checks of inventory/*.yml.

inv() { # python edits to H (hosts), N (network), S (services) -> violations
  python3 - > "$SANDBOX/p.log" 2>&1 <<EOF2
import sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from inventory_policy import inventory_violations
L = lambda f: yaml.safe_load(open('$REPO_DIR/' + f))
H, N, S = L('inventory/hosts.yml'), L('inventory/network.yml'), L('inventory/services.yml')
g = {x['id']: x for k in ('lxc', 'vm') for x in H['guests'][k]}
svc = {x['name']: x for x in S['services']}
$1
print('\n'.join(inventory_violations(H, N, S, {'autoheal', 'scrutiny-collector'})))
EOF2
}

test_current_inventory_passes() {
  inv ''
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_fields_and_unique() {
  inv '
del g[110]["node"]
g[111]["state"] = "paused"
H["guests"]["lxc"].append(dict(g[112]))
S["services"].append(dict(svc["Immich"]))'
  assert_file_contains "$SANDBOX/p.log" "fields: lxc 110: no node"
  assert_file_contains "$SANDBOX/p.log" "fields: lxc 111: state 'paused' is not one of"
  assert_file_contains "$SANDBOX/p.log" "unique: guest id 112 appears 2 times"
  assert_file_contains "$SANDBOX/p.log" "unique: service name 'Immich' appears 2 times"
  assert_file_contains "$SANDBOX/p.log" "unique: backup label 'apps' appears 2 times"
}

test_references() {
  inv '
g[113]["node"] = "pve-nope"
H["proxmox_cluster"]["ha_resources"] = [{"guest": "ct:999"}]
svc["Immich"]["host"] = "lxc-999"
svc["Paperless-ngx"]["node"] = "pve-gpu"
svc["Paperless-ngx"]["public_host"] = "nope.burney.network"
S["service_groups"][0]["members"].append("Ghost")
N["vip"]["nodes"][0]["master"] = "lxc-103 on pve-gpu"'
  assert_file_contains "$SANDBOX/p.log" "refs: lxc 113: node 'pve-nope' is not a cluster node"
  assert_file_contains "$SANDBOX/p.log" "refs: HA resource 'ct:999' is not an inventory guest"
  assert_file_contains "$SANDBOX/p.log" "refs: service Immich: host 'lxc-999' is not in inventory/hosts.yml"
  assert_file_contains "$SANDBOX/p.log" "refs: service Paperless-ngx: node 'pve-gpu', but lxc-119 is on 'pve-exu'"
  assert_file_contains "$SANDBOX/p.log" "refs: service Paperless-ngx: public_host 'nope.burney.network' is not a Caddy site"
  assert_file_contains "$SANDBOX/p.log" "member 'Ghost' is not a service"
  assert_file_contains "$SANDBOX/p.log" "refs: vip 192.168.1.10: 'lxc-103 on pve-gpu' does not match"
}

test_ip_consistency() {
  inv '
g[114]["ip"] = "192.168.1.63"
g[115]["ip"] = "10.9.9.9"
g[123]["ip"] = "192.168.1.300"
g[104].pop("ip_observed")
N["addresses"].append({"ip": "192.168.1.99", "host": "lxc-124 (scrutiny)"})'
  assert_file_contains "$SANDBOX/p.log" "ip: 192.168.1.63 is used by lxc-113, lxc-114"
  assert_file_contains "$SANDBOX/p.log" "ip: lxc-115: 10.9.9.9 is outside the LAN 192.168.1.0/24"
  assert_file_contains "$SANDBOX/p.log" "ip: lxc-123: '192.168.1.300' is not an IPv4 address"
  assert_file_contains "$SANDBOX/p.log" "ip: lxc-104: ip is dhcp but no ip_observed is recorded"
  assert_file_contains "$SANDBOX/p.log" "ip: network.yml addresses 192.168.1.99 (lxc-124 (scrutiny)): inventory/hosts.yml has 192.168.1.69"
  # extra_ips on an isolated bridge are not LAN addresses
  assert_file_lacks "$SANDBOX/p.log" "10.31.0.3"
}

test_backup_coverage() {
  inv '
g[112]["backup"] = None
g[115]["backup"] = {"label": "ops", "type": "docker", "sources": ["/x"]}
g[124]["stacks"] = ["autoheal"]; g[124]["backup"] = None'
  assert_file_contains "$SANDBOX/p.log" "backup: lxc 112: runs actual-budget, tasks-md, vikunja but has no backup sources"
  assert_file_contains "$SANDBOX/p.log" "backup: lxc 115: backup type docker but no stacks"
  assert_file_lacks "$SANDBOX/p.log" "lxc 124"
}

test_old_services_inventory_fails() {
  # The three wrong entries services.yml had before 2026-12-14.
  inv "
for s in S['services']:
    if s['name'] == 'Immich': s['public_host'] = 'photos.burney.network'
    if s['name'] == 'Trilium': s['public_host'] = 'notes.burney.network'
    if s['name'] == 'burntv media share': s['public_host'] = 'SMB pool'"
  assert_file_contains "$SANDBOX/p.log" "service Immich: public_host 'photos.burney.network' is not a Caddy site"
  assert_file_contains "$SANDBOX/p.log" "service Trilium: public_host 'notes.burney.network'"
  assert_file_contains "$SANDBOX/p.log" "service burntv media share: public_host 'SMB pool'"
}

test_storage_disks_match_hosts_by_serial() {
  inv "
ST = L('inventory/storage.yml')
ST['burndev_data_disks'][0].pop('serial'); ST['burndev_data_disks'][0]['device'] = 'sdf'
ST['burndev_data_disks'][1]['serial'] = 'NOPE'
print('\n'.join(inventory_violations(H, N, S, set(), ST)))
raise SystemExit"
  assert_file_contains "$SANDBOX/p.log" "disk: storage.yml burndev disk disk1: no serial (device 'sdf' is not stable across boots)"
  assert_file_contains "$SANDBOX/p.log" "disk: storage.yml serial NOPE is not a burndev disk in hosts.yml"
  assert_file_contains "$SANDBOX/p.log" "disk: hosts.yml burndev disk ZR50CADF is missing from storage.yml"
}

test_old_storage_inventory_fails() {
  # Before 2026-12-14 storage.yml named burndev disks by device letter.
  inv "
ST = L('inventory/storage.yml')
for d in ST['burndev_data_disks']: d['device'] = 'sd?'; d.pop('serial')
ST['burndev_data_disks'][0]['device'] = 'sdf'
print('\n'.join(inventory_violations(H, N, S, {'autoheal', 'scrutiny-collector'}, ST))); raise SystemExit"
  assert_file_contains "$SANDBOX/p.log" "disk: storage.yml burndev disk disk1: no serial (device 'sdf'"
  inv "print('\n'.join(inventory_violations(H, N, S, {'autoheal', 'scrutiny-collector'}, L('inventory/storage.yml')))); raise SystemExit"
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}
