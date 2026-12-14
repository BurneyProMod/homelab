#!/usr/bin/env bash
# config/hosts.yaml is written and read only through PyYAML: the renderer
# quotes any value that would not read back as the same text, and
# lib-config.sh fails loudly without PyYAML instead of grep-parsing; its
# getters resolve hosts from the inventory (no copies in scripts).

renderer() { # python code using module r (scripts/render-backup-config.py)
  python3 -c "import importlib.util, sys
spec = importlib.util.spec_from_file_location('r', '$REPO_DIR/scripts/render-backup-config.py')
r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
$1" > "$SANDBOX/p.log" 2>&1
}

test_awkward_values_read_back_unchanged() {
  renderer '
import yaml
vals = ["yes", "no", "on", "null", "~", "0123", "1e3", "true", "-", "", "a b", "C:\\dir", "x\ny", "#c", "50%", "pve-core", 110, "192.168.1.60"]
for v in vals:
    row = r.row({"k": v})
    back = yaml.safe_load(row)["k"]
    print(repr(v), row, "OK" if r._as_read(back) == r._as_read(v) else "BAD")
'
  assert_file_lacks "$SANDBOX/p.log" "BAD"
  assert_file_contains "$SANDBOX/p.log" "'yes' { k: \"yes\" }"
  assert_file_contains "$SANDBOX/p.log" "'0123' { k: \"0123\" }"
  assert_file_contains "$SANDBOX/p.log" "'C:\\\\dir' { k: \"C:\\\\dir\" }"
  # unchanged shapes for what the inventory holds today
  assert_file_contains "$SANDBOX/p.log" "'pve-core' { k: pve-core }"
  assert_file_contains "$SANDBOX/p.log" "110 { k: 110 }"
  assert_file_contains "$SANDBOX/p.log" "'true' { k: true }"
  assert_file_contains "$SANDBOX/p.log" "'' { k: \"\" }"
}

test_rendered_manifest_is_unchanged() {
  python3 "$REPO_DIR/scripts/render-backup-config.py" --check > "$SANDBOX/p.log" 2>&1 || fail "$(cat "$SANDBOX/p.log")"
}

test_lib_config_without_pyyaml_fails_loudly() {
  # python3 that cannot see site/dist-packages, so `import yaml` fails
  printf '#!/bin/sh\nexec /usr/bin/python3 -I -S "$@"\n' > "$SANDBOX/bin/python3"
  chmod +x "$SANDBOX/bin/python3"
  ! "$SANDBOX/bin/python3" -c 'import yaml' 2>/dev/null || fail "test python3 still imports yaml"
  for getter in cfg_guests cfg_nodes cfg_guests_backup; do
    RC=0
    bash -c "source '$REPO_DIR/scripts/lib-config.sh'; $getter" > "$SANDBOX/out" 2> "$SANDBOX/err" || RC=$?
    [ "$RC" -ne 0 ] || fail "$getter succeeded without PyYAML"
    assert_eq "$(cat "$SANDBOX/out")" "" "$getter printed data:"
    assert_file_contains "$SANDBOX/err" "PyYAML is required"
  done
}

cfg() { bash -c "source '$REPO_DIR/scripts/lib-config.sh'; $1" > "$SANDBOX/out" 2> "$SANDBOX/err"; }

test_guest_lookups_by_name_and_role() {
  cfg 'cfg_guest_named operations'
  assert_eq "$(cat "$SANDBOX/out")" "115 pve-a 192.0.2.65"
  cfg 'cfg_guests_role edge'
  assert_eq "$(tr '\n' '|' < "$SANDBOX/out")" "101 pve-b 192.0.2.40|103 pve-a 192.0.2.42|"
  # both Caddy LXCs are named "caddy": a name lookup must not pick one
  RC=0; cfg 'cfg_guest_named caddy' || RC=$?
  [ "$RC" -ne 0 ] || fail "ambiguous name resolved"
  assert_eq "$(cat "$SANDBOX/out")" ""
  assert_file_contains "$SANDBOX/err" "no single enabled guest named 'caddy'"
}

test_nas_mount_uses_the_host_key() {
  HOSTS_YAML="$REPO_DIR/config/hosts.yaml" cfg 'cfg_nas_mount burndev; cfg_nas_mount pve'
  assert_eq "$(tr '\n' '|' < "$SANDBOX/out")" "/mnt/syn|/mnt/synology/homelab|"
}
