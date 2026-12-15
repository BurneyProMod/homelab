#!/usr/bin/env bash
# scripts/homelab-health-check.sh: exit codes, partial runs, publishing.

health() { # args: checks
  mkdir -p "$SANDBOX/tf" "$SANDBOX/ha"
  cat > "$SANDBOX/fake-ansible" <<'SH'
#!/bin/sh
echo 'h1 | CHANGED | rc=0 | (stdout) 2'
echo 'h2 | UNREACHABLE! => {"msg": "timed out"}'
SH
  chmod +x "$SANDBOX/fake-ansible"
  RC=0
  STATE="$SANDBOX/state" PROM_FILE="$SANDBOX/tf/homelab_health.prom" HA_BACKUP_DIR="$SANDBOX/ha" \
    HEALTH_ANSIBLE="$SANDBOX/fake-ansible" \
    bash "$REPO_DIR/scripts/homelab-health-check.sh" "$@" > "$SANDBOX/h.log" 2>&1 || RC=$?
}
m() { awk -v k="$1" 'index($0, k) == 1 {print $2}' "$SANDBOX/tf/homelab_health.prom"; }

test_result_exit_code_and_unreachable_host_are_published() {
  mkdir -p "$SANDBOX/ha"; touch "$SANDBOX/ha/backup.tar"
  PUBLISH=1 health ha-backup
  assert_eq "$RC" 0 "$(cat "$SANDBOX/h.log")"
  assert_eq "$(m 'homelab_check_success{check="ha-backup"}')" 1
  assert_eq "$(m 'homelab_check_exit_code{check="ha-backup"}')" 0
  assert_eq "$(m 'homelab_containers_unhealthy{host="h1"}')" 2
  assert_eq "$(m 'homelab_containers_check_ok{host="h1"}')" 1
  assert_eq "$(m 'homelab_containers_check_ok{host="h2"}')" 0
  assert_file_lacks "$SANDBOX/tf/homelab_health.prom" 'homelab_containers_unhealthy{host="h2"}'
  assert_file_contains "$SANDBOX/h.log" "containers: could not ask h2"
}

test_failed_check_records_its_exit_code() {
  PUBLISH=1 health ha-backup   # no backup at all
  assert_eq "$(m 'homelab_check_success{check="ha-backup"}')" 0
  assert_eq "$(m 'homelab_check_exit_code{check="ha-backup"}')" 1
  assert_file_contains "$SANDBOX/h.log" "ha-backup ok=0 rc=1"
}

test_partial_run_does_not_replace_the_metrics() {
  mkdir -p "$SANDBOX/tf"; echo "full set" > "$SANDBOX/tf/homelab_health.prom"
  health ha-backup
  assert_eq "$RC" 0
  assert_eq "$(cat "$SANDBOX/tf/homelab_health.prom")" "full set"
  assert_file_contains "$SANDBOX/h.log" "metrics not published"
}

test_publish_renames_when_it_can_else_writes_in_place() {
  mkdir -p "$SANDBOX/tf"; echo old > "$SANDBOX/tf/homelab_health.prom"
  local i0; i0=$(stat -c %i "$SANDBOX/tf/homelab_health.prom")
  PUBLISH=1 health ha-backup
  [ "$(stat -c %i "$SANDBOX/tf/homelab_health.prom")" != "$i0" ] || fail "not renamed"
  assert_eq "$(find "$SANDBOX/tf" -name '.homelab_health*' | wc -l)" 0
  # root-owned directory (as installed today): our file, rewritten in place
  i0=$(stat -c %i "$SANDBOX/tf/homelab_health.prom"); chmod 555 "$SANDBOX/tf"
  PUBLISH=1 health ha-backup
  chmod 755 "$SANDBOX/tf"
  assert_eq "$RC" 0
  assert_eq "$(stat -c %i "$SANDBOX/tf/homelab_health.prom")" "$i0"
  assert_file_contains "$SANDBOX/tf/homelab_health.prom" "homelab_health_last_run_timestamp"
}

test_cron_path_finds_kubectl_in_usr_local_bin() {
  # cron runs with PATH=/usr/bin:/bin; kubectl is in /usr/local/bin on burndev.
  mkdir -p "$SANDBOX/localbin"
  printf '#!/bin/sh\necho "$*" >> "%s/kubectl.called"\nexit 1\n' "$SANDBOX" > "$SANDBOX/localbin/kubectl"
  chmod +x "$SANDBOX/localbin/kubectl"
  PATH=/usr/bin:/bin HEALTH_EXTRA_PATH="$SANDBOX/localbin" health k8s
  [ -s "$SANDBOX/kubectl.called" ] || fail "kubectl in HEALTH_EXTRA_PATH was not found: $(cat "$SANDBOX/state/health/k8s.log")"
  assert_file_lacks "$SANDBOX/state/health/k8s.log" "kubectl not found"
}
