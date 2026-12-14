#!/usr/bin/env bash
# scripts/k3s_maintenance.py against tests/fixtures/fake-kube.py, case by case.
# tests/integration/k3s.sh checks the same requests against a real k3s.

km() { # args -> $RC, output in $SANDBOX/k.log
  RC=0
  python3 "$REPO_DIR/scripts/k3s_maintenance.py" --kubectl "python3 $REPO_DIR/tests/fixtures/fake-kube.py" \
    --wait 1 --poll 0 "$@" > "$SANDBOX/k.log" 2>&1 || RC=$?
}
mark() { # name key value: put an annotation on an object, as an earlier run would
  python3 - "$@" <<'PY'
import json, os, sys
f = os.environ["SANDBOX"] + "/k3s.json"
st = json.load(open(f))
o = next(o for o in st["objects"] if o["metadata"]["name"] == sys.argv[1])
o["metadata"].setdefault("annotations", {})["homelab.burney.network/" + sys.argv[2]] = sys.argv[3]
json.dump(st, open(f, "w"))
PY
}
setf() { # name pyexpr-assignment on o
  python3 - "$@" <<'PY'
import json, os, sys
f = os.environ["SANDBOX"] + "/k3s.json"
st = json.load(open(f))
if sys.argv[2] == "DELETE":
    st["objects"] = [o for o in st["objects"] if o["metadata"]["name"] != sys.argv[1]]
else:
    o = next(o for o in st["objects"] if o["metadata"]["name"] == sys.argv[1])
    exec(sys.argv[2])
json.dump(st, open(f, "w"))
PY
}
init() { k3s_state "$@"; km pending; }   # pending: first read seeds k3s.json

test_intentionally_stopped_and_suspended_objects_are_left_alone() {
  init "default Deployment off 0" "default CronJob nightly suspended" "default Job old done" \
       "default Job nopvc active nopvc" "default Deployment web 1"
  km quiesce
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_marks)" "web"
  assert_file_lacks "$SANDBOX/k.log" "off"
  assert_file_lacks "$SANDBOX/k.log" "nightly"
  assert_file_lacks "$SANDBOX/k.log" "old"
  assert_file_lacks "$SANDBOX/k.log" "nopvc"
}

test_cronjob_and_active_job_with_pvc_are_suspended_and_resumed() {
  init "tools CronJob sync active" "tools Job sync-1 active"
  km --namespaces tools quiesce
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_field sync 'o["spec"]["suspend"]')" True
  assert_eq "$(k3s_field sync-1 'o["spec"]["suspend"]')" True
  km --namespaces tools restore
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_field sync 'o["spec"]["suspend"]')" False
  assert_eq "$(k3s_field sync-1 'o["spec"]["suspend"]')" False
  assert_eq "$(k3s_marks)" ""
}

test_object_without_annotations_gets_the_map_added() {
  init "default Deployment bare 2 noann"
  km quiesce
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_field bare 'o["metadata"]["annotations"]')" "{'homelab.burney.network/backup-replicas': '2'}"
  km restore
  assert_eq "$(k3s_replicas bare)" 2
}

test_interrupted_run_is_restored_from_the_object_itself() {
  init "default Deployment web 0"
  mark web backup-replicas 3       # scaled down by a run that never restored
  km pending
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/k.log" "default/Deployment/web: homelab.burney.network/backup-replicas=3"
  km restore
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_replicas web)" 3
  assert_eq "$(k3s_marks)" ""
}

test_restored_by_someone_else_only_clears_the_mark() {
  init "default Deployment web 3"
  mark web backup-replicas 3
  km restore
  assert_eq "$RC" 0
  assert_eq "$(k3s_replicas web)" 3
  assert_eq "$(k3s_marks)" ""
}

test_count_changed_during_the_window_is_left_for_a_person() {
  init "default Deployment web 5"
  mark web backup-replicas 2       # we set 0; someone set 5 since
  km restore
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/k.log" "NEEDS ATTENTION default/Deployment/web: replicas changed to 5 during the backup (it set 0; original 2)"
  assert_file_contains "$SANDBOX/k.log" "kubectl -n default annotate deployment web homelab.burney.network/backup-replicas-"
  assert_eq "$(k3s_replicas web)" 5 "not overwritten"
  assert_eq "$(k3s_marks)" "web" "mark kept"
  # ...and a backup will not quiesce on top of it.
  km quiesce
  assert_eq "$RC" 3
  assert_file_contains "$SANDBOX/k.log" "earlier run's changes need attention; not quiescing"
  assert_eq "$(k3s_replicas web)" 5
}

test_garbage_mark_is_not_trusted() {
  init "default Deployment web 0"
  mark web backup-replicas "two"
  km restore
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/k.log" "is not a count; left as is"
  assert_eq "$(k3s_replicas web)" 0
}

test_deleted_and_recreated_workloads() {
  init "default Deployment web 2" "default Deployment db 1"
  km quiesce
  assert_eq "$RC" 0
  setf web DELETE                                         # deleted: its mark goes with it
  setf db 'o["metadata"]["annotations"] = {}; o["spec"]["replicas"] = 4'   # recreated: no mark
  km restore
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_eq "$(k3s_replicas db)" 4 "recreated workload untouched"
  assert_eq "$(k3s_marks)" ""
}

test_api_failure_during_restore_keeps_the_mark_and_retries_later() {
  init "default Deployment web 2"
  km quiesce
  touch "$SANDBOX/fail-patch-web"
  km restore
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/k.log" "NEEDS ATTENTION default/Deployment/web: could not scale back to 2: Error from server (InternalError)"
  assert_eq "$(k3s_marks)" "web"
  rm "$SANDBOX/fail-patch-web"
  km restore
  assert_eq "$RC" 0
  assert_eq "$(k3s_replicas web)" 2
}

test_failed_scale_down_undoes_earlier_ones() {
  init "default Deployment a 1" "default Deployment b 1"
  touch "$SANDBOX/fail-patch-b"
  km quiesce
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/k.log" "default/Deployment/b: not changed (Error from server (InternalError)"
  assert_eq "$(k3s_replicas a)" 1
  assert_eq "$(k3s_marks)" ""
}

test_undo_that_also_fails_is_exit_3() {
  init "default Deployment a 1" "default Deployment b 1"
  echo 1 > "$SANDBOX/fail-patch-a"   # a: scale-down works, undo fails
  touch "$SANDBOX/fail-patch-b"
  km quiesce
  assert_eq "$RC" 3
  assert_eq "$(k3s_marks)" "a"
}

test_lease_is_exclusive_reentrant_and_released_only_by_its_holder() {
  init "default Deployment web 1"
  km lease-acquire backup@lxc115
  assert_eq "$RC" 0
  km lease-acquire backup@lxc115
  assert_eq "$RC" 0; assert_file_contains "$SANDBOX/k.log" "lease already held by backup@lxc115"
  km lease-acquire deploy@burndev
  assert_eq "$RC" 75; assert_file_contains "$SANDBOX/k.log" "cluster maintenance lock held by 'backup@lxc115'"
  km lease-release deploy@burndev
  assert_eq "$RC" 0; assert_file_contains "$SANDBOX/k.log" "left in place"
  km lease-acquire deploy@burndev
  assert_eq "$RC" 75
  km lease-release backup@lxc115
  assert_eq "$RC" 0
  km lease-acquire deploy@burndev
  assert_eq "$RC" 0
  km lease-release nobody
  km lease-release deploy@burndev
  km lease-release deploy@burndev
  assert_eq "$RC" 0; assert_file_contains "$SANDBOX/k.log" "lease not held"
}

test_expired_lease_is_taken_over() {
  init "default Deployment web 1"
  km --duration 1 lease-acquire crashed@runner
  python3 - <<'PY'
import json, os
f = os.environ["SANDBOX"] + "/k3s.json"
st = json.load(open(f))
st["leases"]["homelab-maintenance"]["spec"]["renewTime"] = "2026-01-01T00:00:00.000000Z"
json.dump(st, open(f, "w"))
PY
  km lease-acquire backup@lxc115
  assert_eq "$RC" 0 "$(cat "$SANDBOX/k.log")"
  assert_file_contains "$SANDBOX/k.log" "taken over from 'crashed@runner' (expired)"
}
