#!/usr/bin/env bash
# Destination path checks in scripts/render-backup-config.py.

problems() { # JSON rows -> one problem per line
  python3 -c 'import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("r", sys.argv[1]); r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
print("\n".join(r.check_destinations(json.loads(sys.argv[2]))))' "$REPO_DIR/scripts/render-backup-config.py" "$1"
}

test_current_inventory_has_no_problems() {
  python3 "$REPO_DIR/scripts/render-backup-config.py" --check > "$SANDBOX/out.log" 2>&1 || fail "$(cat "$SANDBOX/out.log")"
}

test_slug_collision_is_reported() {
  out="$(problems '[{"blabel":"a","btype":"native","sources":"/x/y_z /x_y/z"}]')"
  [[ "$out" == *"both map to native/a/x_y_z"* ]] || fail "got: $out"
}

test_bad_label_is_reported() {
  out="$(problems '[{"blabel":"../etc","btype":"native","sources":"/x"}]')"
  [[ "$out" == *"use lowercase letters"* ]] || fail "got: $out"
}

test_relative_or_dotted_source_is_reported() {
  out="$(problems '[{"blabel":"a","btype":"native","sources":"srv/a /srv/../etc"}]')"
  assert_eq "$(grep -c 'absolute, normalised' <<< "$out")" 2
}

test_source_named_volumes_collides_for_docker() {
  out="$(problems '[{"blabel":"a","btype":"docker","sources":"/volumes"}]')"
  [[ "$out" == *"volumes/ directory"* ]] || fail "got: $out"
}

test_distinct_sources_pass() {
  assert_eq "$(problems '[{"blabel":"a","btype":"native","sources":"/etc/caddy /var/lib/caddy sqlite:/srv/app.db"}]')" ""
}
