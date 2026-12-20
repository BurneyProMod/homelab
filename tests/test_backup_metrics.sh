#!/usr/bin/env bash
# scripts/backup-metrics.sh vzdump coverage (by VMID identity).

dumpdir() { echo "$NAS_ROOT/backups/hosts/proxmox/$1/dump"; }
archive() { # node vmid age_hours [kind]
  mkdir -p "$(dumpdir "$1")"
  local f; f="$(dumpdir "$1")/vzdump-${4:-lxc}-$2-2026_12_12-02_00_00.tar.zst"
  touch -d "@$(( $(date +%s) - $3 * 3600 ))" "$f"
}
metrics() {
  export TEXTFILE_DIR="$SANDBOX/textfile" INVENTORY="${INVENTORY:-$REPO_DIR/tests/fixtures/inventory-hosts.yml}"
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

test_retired_guest_is_not_expected() {
  sed 's/{id: 202,/{id: 202, vzdump: false,/' "$REPO_DIR/tests/fixtures/inventory-hosts.yml" > "$SANDBOX/hosts.yml"
  INVENTORY="$SANDBOX/hosts.yml"
  archive pve-a 201 2; archive pve-c 203 2 qemu
  metrics
  assert_eq "$(val homelab_backup_expected_guests pve-b)" 0
  assert_eq "$(val homelab_backup_expected_guests pve-a)" 1
}

# ── states (ok / failed / stale / unknown) and publishing ────────────────────
state() { # job -> the state whose series is 1
  awk -v l="job=\"$1\"" 'index($0, "homelab_backup_state{") == 1 && index($0, l) && $2 == 1 {
    match($0, /state="[a-z]+"/); print substr($0, RSTART + 7, RLENGTH - 8)}' "$SANDBOX/textfile/homelab_backup.prom"
}
jval() { awk -v m="$1{" -v l="job=\"$2\"" 'index($0, m) == 1 && index($0, l) {print $2}' "$SANDBOX/textfile/homelab_backup.prom"; }
app_status() { # json
  mkdir -p "$NAS_ROOT/backups/homelab"; echo "$1" > "$NAS_ROOT/backups/homelab/backup-status.json"
}

test_vzdump_ok_failed_stale_and_real_last_success() {
  archive pve-a 201 2; archive pve-c 203 50
  metrics
  assert_eq "$RC" 0 "exit ($(cat "$SANDBOX/out.log"))"
  assert_eq "$(state vzdump-pve-a)" ok
  assert_eq "$(state vzdump-pve-b)" stale   # no dump dir at all
  assert_eq "$(state vzdump-pve-c)" stale
  # stale keeps the real time of the newest archive (was zeroed)
  local want=$(( $(date +%s) - 50 * 3600 ))
  [ "$(( $(jval homelab_backup_last_success_seconds vzdump-pve-c) - want ))" -le 5 ] || fail "last_success zeroed or wrong"
  archive pve-b 999 1   # fresh run, but not the expected guest
  metrics
  assert_eq "$(state vzdump-pve-b)" failed
}

test_app_data_states_from_the_runner_status() {
  local now; now=$(date +%s)
  app_status "{\"last_attempt\": $now, \"last_success\": $((now - 90000)), \"success\": false}"
  metrics
  assert_eq "$(state app-data)" failed
  assert_eq "$(jval homelab_backup_last_success_seconds app-data)" "$((now - 90000))"
  app_status "{\"last_attempt\": $((now - 200000)), \"last_success\": $((now - 200000)), \"success\": true}"
  metrics
  assert_eq "$(state app-data)" stale
  app_status "not json"
  metrics
  assert_eq "$RC" 0
  assert_eq "$(state app-data)" unknown
  assert_file_contains "$SANDBOX/out.log" "cannot parse"
}

test_unmounted_nas_is_unknown_not_failed() {
  export NAS_ROOT="$SANDBOX/not-mounted"; mkdir -p "$NAS_ROOT"
  metrics
  assert_eq "$RC" 0
  for j in app-data vzdump-pve-a burndev-config homeassistant; do
    assert_eq "$(state "$j")" unknown "$j"
  done
  assert_eq "$(awk '/^homelab_backup_collector_success/ {print $2}' "$SANDBOX/textfile/homelab_backup.prom")" 0
  assert_file_lacks "$SANDBOX/textfile/homelab_backup.prom" "homelab_backup_storage_total_bytes{"
}

test_every_job_has_one_state_and_matches_the_missing_rule() {
  metrics
  local rules="$REPO_DIR/iac/docker/kwsdisplay/monitoring/grafana/provisioning/alerting/alert_rules.yml"
  # one state per job
  local multi; multi=$(awk 'index($0, "homelab_backup_state{") == 1 && $2 == 1 {match($0, /job="[^"]+"/); print substr($0, RSTART, RLENGTH)}' \
    "$SANDBOX/textfile/homelab_backup.prom" | sort | uniq -d)
  assert_eq "$multi" ""
  # jobs emitted (fixture nodes pve-a/b/c) vs the rule's absent() list (live nodes)
  local emitted wanted
  emitted=$(grep -oE '^homelab_backup_state\{[^}]*job="[^"]+"' "$SANDBOX/textfile/homelab_backup.prom" \
    | grep -oE 'job="[^"]+"' | cut -d'"' -f2 | sed 's/^vzdump-.*/vzdump-NODE/' | sort -u)
  wanted=$(python3 - "$rules" "$REPO_DIR/inventory/hosts.yml" <<'PY'
import re, sys, yaml
r = yaml.safe_load(open(sys.argv[1]))
nodes = yaml.safe_load(open(sys.argv[2]))["proxmox_cluster"]["nodes"]
rule = next(x for g in r["groups"] for x in g["rules"] if x["uid"] == "backup-missing")
jobs = set(re.findall(r'exported_job="([^"]+)"', rule["data"][0]["model"]["expr"]))
vz = {j for j in jobs if j.startswith("vzdump-")}
assert vz == {f"vzdump-{n}" for n in nodes}, (vz, nodes)
print("\n".join(sorted((jobs - vz) | {"vzdump-NODE"})))
PY
)
  assert_eq "$emitted" "$wanted"
}

test_publish_replaces_the_file_atomically() {
  mkdir -p "$SANDBOX/textfile"; echo "old" > "$SANDBOX/textfile/homelab_backup.prom"
  local before; before=$(stat -c %i "$SANDBOX/textfile/homelab_backup.prom")
  metrics
  assert_eq "$RC" 0
  [ "$(stat -c %i "$SANDBOX/textfile/homelab_backup.prom")" != "$before" ] || fail "rewritten in place, not renamed"
  assert_eq "$(stat -c %a "$SANDBOX/textfile/homelab_backup.prom")" 644
  assert_eq "$(find "$SANDBOX/textfile" -name '.homelab_backup*' | wc -l)" 0
}

drill_metric() { awk -v m="$1{" 'index($0, m) == 1 {print $2}' "$SANDBOX/textfile/homelab_backup.prom"; }

test_restore_drill_metrics_say_what_was_sampled() {
  mkdir -p "$NAS_ROOT/backups/homelab"
  metrics
  assert_eq "$(drill_metric homelab_restore_test_last_success_seconds)" 0 "no drill yet must read as never"
  local now; now=$(date +%s)
  echo "{\"last_attempt\": $now, \"last_success\": $((now - 86400 * 40)), \"success\": false, \"sampled_targets\": 1, \"eligible_targets\": 7}" \
    > "$NAS_ROOT/backups/homelab/restore-drill.json"
  metrics
  assert_eq "$RC" 0
  assert_eq "$(drill_metric homelab_restore_test_last_success_seconds)" "$((now - 86400 * 40))"
  assert_eq "$(drill_metric homelab_restore_test_success)" 0
  assert_eq "$(drill_metric homelab_restore_test_sampled_targets)/$(drill_metric homelab_restore_test_eligible_targets)" "1/7"
  assert_file_contains "$SANDBOX/textfile/homelab_backup.prom" "A drill restores ONE sampled target in isolation."
}

test_restore_drill_not_reported_without_the_nas() {
  export NAS_ROOT="$SANDBOX/not-mounted"; mkdir -p "$NAS_ROOT"
  metrics
  assert_file_lacks "$SANDBOX/textfile/homelab_backup.prom" "homelab_restore_test_last_success_seconds{"
}
