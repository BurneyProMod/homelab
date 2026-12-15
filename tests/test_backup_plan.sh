#!/usr/bin/env bash
# scripts/backup_plan.py: the backup plan read straight from the inventory, as
# tab-separated lines that bash reads with IFS=$'\t' (no empty field, ever).

PLAN="$REPO_DIR/scripts/backup_plan.py"

inv_copy() { # a writable copy of the fixture inventory
  cp -r "$REPO_DIR/tests/fixtures/inventory" "$SANDBOX/inv"
  export HOMELAB_INVENTORY_DIR="$SANDBOX/inv"
}

plan() { # kind -> $SANDBOX/out, $SANDBOX/err, RC
  RC=0; python3 "$PLAN" "$1" > "$SANDBOX/out" 2> "$SANDBOX/err" || RC=$?
}

edit_inv() { # python editing d (hosts.yml as a dict)
  python3 - "$HOMELAB_INVENTORY_DIR/hosts.yml" <<PY
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
lxc = {g["name"]: g for g in d["guests"]["lxc"]}
$1
yaml.safe_dump(d, open(sys.argv[1], "w"), sort_keys=False)
PY
}

test_fixture_plan_matches_the_golden_output() {
  local kind
  for kind in guests standalone postgres k3s runner targets; do
    echo "[$kind]"
    python3 "$PLAN" "$kind" || fail "$kind failed"
  done > "$SANDBOX/plan"
  grep -v '^#' "$REPO_DIR/tests/fixtures/backup-plan.golden" > "$SANDBOX/golden"
  diff "$SANDBOX/golden" "$SANDBOX/plan" > "$SANDBOX/diff" || fail "$(cat "$SANDBOX/diff")"
}

test_repository_inventory_plans_cleanly() {
  HOMELAB_INVENTORY_DIR="" plan check
  assert_eq "$RC" 0 "$(cat "$SANDBOX/err")"
  assert_file_contains "$SANDBOX/out" "OK: backup plan:"
}

test_empty_and_listed_fields_survive_bash_tab_splitting() {
  inv_copy
  # jump set, pause set, a second source; dbhost keeps jump and pause empty
  edit_inv 'lxc["app2"]["backup"].update(jump="root@192.0.2.40", sources=["/srv/app2", "sqlite:/srv/app2/x.db"], pause=["/srv/app2"])'
  python3 "$PLAN" guests > "$SANDBOX/g" || fail "planner failed"
  local n=0 label ip btype jump pause sources
  while IFS=$'\t' read -r label ip btype jump pause sources; do
    n=$((n + 1))
    case "$label" in
      app2)
        assert_eq "$ip|$btype|$jump|$pause|$sources" "192.0.2.20|docker|root@192.0.2.40|/srv/app2|/srv/app2 sqlite:/srv/app2/x.db" ;;
      dbhost)
        assert_eq "$ip|$btype|$jump|$pause|$sources" "192.0.2.30|docker|-|-|/srv/db" ;;
    esac
  done < "$SANDBOX/g"
  assert_eq "$n" 3
  # every line has exactly six non-empty fields
  assert_eq "$(awk -F'\t' 'NF != 6 { print "bad: " $0 } { for (i = 1; i <= NF; i++) if ($i == "") print "empty: " $0 }' "$SANDBOX/g")" ""
}

test_values_that_would_break_the_tsv_are_refused() {
  inv_copy
  edit_inv 'lxc["app1"]["backup"]["sources"] = ["/srv/my app"]'
  plan guests
  assert_eq "$RC" 1
  assert_eq "$(cat "$SANDBOX/out")" "" "planner printed a partial plan"
  assert_file_contains "$SANDBOX/err" "'/srv/my app' is empty or contains whitespace"
  inv_copy_again() { rm -rf "$SANDBOX/inv"; inv_copy; }
  inv_copy_again
  edit_inv 'lxc["app1"]["backup"]["jump"] = "root@192.0.2.1\troot@192.0.2.2"'
  plan guests
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "contains a tab or newline"
  inv_copy_again
  edit_inv 'lxc["app1"]["backup"]["label"] = ""'
  plan guests
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "backup.label is empty"
}

test_a_stopped_guest_is_not_planned_but_its_label_still_counts() {
  inv_copy
  edit_inv 'lxc["app1"]["state"] = "stopped"; d["guests"]["vm"][0]["state"] = "stopped"'
  plan guests
  assert_eq "$(cut -f1 "$SANDBOX/out" | tr '\n' ' ')" "app2 dbhost "
  plan k3s
  assert_eq "$(cut -f1 "$SANDBOX/out" | tr '\n' ' ')" "k3s-b k3s-c "
  edit_inv 'lxc["app2"]["backup"]["label"] = "app1"'
  plan guests
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "duplicate backup label app1"
}

test_pause_outside_the_sources_is_refused() {
  inv_copy
  edit_inv 'lxc["app2"]["backup"]["pause"] = ["/srv/vault"]'
  plan guests
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "backup.pause must list docker sources of the same guest"
}

test_postgres_target_must_match_a_label() {
  inv_copy
  sed -i 's/label: dbhost,/label: nodb,/' "$HOMELAB_INVENTORY_DIR/backup.yml"
  plan postgres
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "pg_target nodb matches no backup label"
}

test_runner_must_name_exactly_one_guest() {
  inv_copy
  # both Caddy LXCs are named "caddy": a name lookup must not pick one
  sed -i 's/runner: operations/runner: caddy/' "$HOMELAB_INVENTORY_DIR/backup.yml"
  plan runner
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "backup.runner 'caddy' must name exactly one guest (found 2)"
  sed -i 's/runner: caddy/runner: operations/; s/schedule: .*/schedule: "0 4 * *"/' "$HOMELAB_INVENTORY_DIR/backup.yml"
  plan runner
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/err" "is not a five-field cron schedule"
}

test_without_pyyaml_it_fails_loudly() {
  # python3 that cannot see site/dist-packages, so `import yaml` fails
  printf '#!/bin/sh\nexec /usr/bin/python3 -I -S "$@"\n' > "$SANDBOX/bin/python3"
  chmod +x "$SANDBOX/bin/python3"
  ! "$SANDBOX/bin/python3" -c 'import yaml' 2>/dev/null || fail "test python3 still imports yaml"
  RC=0; "$SANDBOX/bin/python3" "$PLAN" guests > "$SANDBOX/out" 2> "$SANDBOX/err" || RC=$?
  assert_eq "$RC" 1
  assert_eq "$(cat "$SANDBOX/out")" ""
  assert_file_contains "$SANDBOX/err" "PyYAML is required"
}

test_unknown_kind_is_a_usage_error() {
  plan everything
  assert_eq "$RC" 2
}

test_the_runner_refuses_a_plan_line_with_a_missing_or_empty_field() {
  # the runner's own reader, fed a planner that prints the lines in $PLAN_OUT
  log() { echo "$*"; }
  eval "$(sed -n '/^plan() {/,/^}/p' "$REPO_DIR/scripts/backup-app-data.sh")"
  export PLAN_OUT="$SANDBOX/lines"
  printf '#!/bin/sh\ncat "$PLAN_OUT"\n' > "$SANDBOX/bin/python3"
  chmod +x "$SANDBOX/bin/python3"
  printf 'a\tb c\t-\nd\te\tf\n' > "$PLAN_OUT"
  plan ROWS guests 3
  assert_eq "${#ROWS[@]}" 2
  assert_eq "${ROWS[0]}" $'a\tb c\t-'
  : > "$PLAN_OUT"; plan ROWS guests 3
  assert_eq "${#ROWS[@]}" 0
  local bad got
  for bad in $'a\tb' $'a\t\tc' $'a\tb\tc\td' $'a\tb\t'; do
    printf 'x\ty\tz\n%s\n' "$bad" > "$PLAN_OUT"
    RC=0; got="$(plan ROWS guests 3)" || RC=$?
    assert_eq "$RC" 1 "accepted: $bad"
    [[ "$got" == *"malformed line in the backup plan (guests)"* ]] || fail "$bad: $got"
  done
}

# ── destination checks (no two sources may share a backup path) ──
problems() { # JSON rows -> one problem per line
  python3 -c 'import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("p", sys.argv[1]); p = importlib.util.module_from_spec(spec); spec.loader.exec_module(p)
print("\n".join(p.check_destinations(json.loads(sys.argv[2]))))' "$PLAN" "$1"
}

test_slug_collision_is_reported() {
  out="$(problems '[{"label":"a","type":"native","sources":["/x/y_z","/x_y/z"]}]')"
  [[ "$out" == *"both map to native/a/x_y_z"* ]] || fail "got: $out"
}

test_bad_label_is_reported() {
  out="$(problems '[{"label":"../etc","type":"native","sources":["/x"]}]')"
  [[ "$out" == *"use lowercase letters"* ]] || fail "got: $out"
}

test_relative_or_dotted_source_is_reported() {
  out="$(problems '[{"label":"a","type":"native","sources":["srv/a","/srv/../etc"]}]')"
  assert_eq "$(grep -c 'absolute, normalised' <<< "$out")" 2
}

test_source_named_volumes_collides_for_docker() {
  out="$(problems '[{"label":"a","type":"docker","sources":["/volumes"]}]')"
  [[ "$out" == *"volumes/ directory"* ]] || fail "got: $out"
}

test_distinct_sources_pass() {
  assert_eq "$(problems '[{"label":"a","type":"native","sources":["/etc/caddy","/var/lib/caddy","sqlite:/srv/app.db"]}]')" ""
}

test_slug_rule_agrees_in_the_planner_backup_and_restore() {
  # The planner's collision check is only valid if backup-app-data.sh (which
  # names the directories) and restore-app-data.sh (which reads them) slug
  # paths exactly as it does.
  local paths=(/etc/caddy /var/lib/caddy /home/npburney/docker/openbao /opt/x_y/z /x/y_z / /a//b /trailing/)
  local f p want got
  for f in backup-app-data.sh restore-app-data.sh; do
    grep -q '^dir_slug() { echo "$1" | sed -e '"'"'s#^/##'"'"' -e '"'"'s#/#_#g'"'"'; }$' "$REPO_DIR/scripts/$f" ||
      fail "$f: dir_slug differs from the rule tested here"
  done
  eval "$(grep '^dir_slug()' "$REPO_DIR/scripts/backup-app-data.sh")"
  for p in "${paths[@]}"; do
    want="$(python3 -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("p", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.slug(sys.argv[2]))' "$PLAN" "$p")"
    got="$(dir_slug "$p")"
    assert_eq "$got" "$want" "slug of $p"
  done
}
