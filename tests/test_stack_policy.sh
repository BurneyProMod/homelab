#!/usr/bin/env bash
# scripts/check-policy.py stacks/probes rules, run against a copy of the repo:
# a host listing a stack that does not exist, a stale probe exemption, and no
# Docker CLI each fail with a clear message.

policy_copy() { # $SANDBOX/r: the files check-policy reads
  P="$SANDBOX/r"
  mkdir -p "$P/iac"
  cp -r "$REPO_DIR/scripts" "$REPO_DIR/inventory" "$REPO_DIR/config" "$P/"
  cp -r "$REPO_DIR/iac/docker" "$REPO_DIR/iac/kubernetes" "$P/iac/"
  rm -f "$P/iac/kubernetes/secrets.yaml"
  mkdir -p "$P/iac/ansible/roles/compose_stack"
  cp -r "$REPO_DIR/iac/ansible/roles/compose_stack/filter_plugins" "$P/iac/ansible/roles/compose_stack/"
}

fake_docker() { # only the two local, read-only calls check-policy makes
  cat > "$SANDBOX/bin/docker" <<'EOF2'
#!/bin/sh
case "$1 $2" in
  "compose version") echo "Docker Compose version v2-fake"; exit 0 ;;
  "compose -f") case " $* " in *" config -q "*) exit 0 ;; esac ;;
esac
echo "BLOCKED in tests: docker $*" >&2
exit 99
EOF2
  chmod +x "$SANDBOX/bin/docker"
}

policy() {
  fake_docker
  RC=0
  python3 "$P/scripts/check-policy.py" > "$SANDBOX/p.log" 2>&1 || RC=$?
}

test_copy_passes() {
  policy_copy
  policy
  assert_eq "$RC" 0 "$(cat "$SANDBOX/p.log")"
}

test_host_listing_a_missing_stack_fails() {
  policy_copy
  sed -i 's/stacks: \[filebrowser, autoheal\]/stacks: [filebrowser, nosuchstack, autoheal]/' "$P/inventory/hosts.yml"
  assert_file_contains "$P/inventory/hosts.yml" nosuchstack
  policy
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/p.log" "files: lists stack 'nosuchstack' in inventory/hosts.yml, but there is no iac/docker/files/nosuchstack/ or iac/docker/_shared/nosuchstack/"
}

test_undeclared_stack_file_fails() {
  policy_copy
  echo "x" > "$P/iac/docker/files/filebrowser/extra.conf"
  sed -i 's|x-homelab-on-change: {restart: \[config.yaml\]}.*||' "$P/iac/docker/files/filebrowser/compose.yaml"
  policy
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/p.log" "files/filebrowser: config.yaml changes would restart nothing"
  assert_file_contains "$SANDBOX/p.log" "files/filebrowser: extra.conf changes would restart nothing"
}

test_malformed_declaration_fails() {
  policy_copy
  sed -i 's|x-homelab-on-change: {restart: \[config.yaml\]}|x-homelab-on-change: {reload: [config.yaml]}|' "$P/iac/docker/files/filebrowser/compose.yaml"
  policy
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/p.log" "files/filebrowser/filebrowser: x-homelab-on-change must be {restart: [path, ...]}"
}

test_stale_probe_exemption_fails() {
  policy_copy
  sed -i 's|^probe_exempt: {}|probe_exempt:\n  tools/gone/app: removed long ago|' "$P/iac/docker/policy.yml"
  policy
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/p.log" "tools/gone/app: stale exemption in iac/docker/policy.yml"
}

test_missing_docker_is_a_clear_error() {
  policy_copy
  mkdir -p "$SANDBOX/nodocker"
  ln -s "$(command -v python3)" "$SANDBOX/nodocker/python3"
  RC=0
  PATH="$SANDBOX/nodocker" python3 "$P/scripts/check-policy.py" > "$SANDBOX/p.log" 2>&1 || RC=$?
  assert_eq "$RC" 2
  assert_file_contains "$SANDBOX/p.log" "check-policy: \`docker\` not found on PATH"
  assert_file_lacks "$SANDBOX/p.log" "Traceback"
}

test_autoheal_overrides_differ_from_shared_only_where_documented() {
  # Two hosts override _shared/autoheal only for documented reasons
  # (identity: watch only labelled containers, so OpenBao is never restarted;
  # kwsdisplay: rootless Docker socket and direct syslog). Anything else must
  # stay identical, so a fix to the shared file cannot silently miss a copy.
  python3 - "$REPO_DIR/iac/docker" <<'PY' > "$SANDBOX/ah.log" 2>&1 || fail "$(cat "$SANDBOX/ah.log")"
import sys, yaml
from pathlib import Path
root = Path(sys.argv[1])
load = lambda h: yaml.safe_load((root / h / "autoheal/compose.yaml").read_text())
shared = load("_shared")
def undo_kwsdisplay(d):
    proxy = d["services"]["socket-proxy"]
    proxy["volumes"] = ["/var/run/docker.sock:/var/run/docker.sock:ro"
                        if v.startswith("/run/user/1000/docker.sock:") else v
                        for v in proxy["volumes"]]
    for name, service in d["services"].items():
        expected = {
            "driver": "syslog",
            "options": {
                "syslog-address": "tcp://192.168.1.65:514",
                "syslog-format": "rfc3164",
                "tag": f"container_{name}",
            },
        }
        assert service["logging"] == expected, f"kwsdisplay {name}: unexpected logging change"
        service["logging"] = shared["services"][name]["logging"]

allowed = {
    "identity": lambda d: d["services"]["autoheal"]["environment"].__setitem__("AUTOHEAL_CONTAINER_LABEL", "all"),
    "kwsdisplay": undo_kwsdisplay,
}
hosts = sorted(p.parent.parent.name for p in root.glob("*/autoheal/compose.yaml") if p.parent.parent.name != "_shared")
assert hosts == sorted(allowed), f"autoheal overrides: {hosts}; document a new one here"
for host, undo in allowed.items():
    doc = load(host)
    undo(doc)
    assert doc == shared, f"{host}/autoheal differs from _shared beyond its documented change"
print("ok")
PY
}

test_container_syslog_tags_fit_rfc3164() {
  python3 - "$REPO_DIR/iac/docker" <<'PY' > "$SANDBOX/tags.log" 2>&1 || fail "$(cat "$SANDBOX/tags.log")"
import sys, yaml
from pathlib import Path
count = 0
for path in Path(sys.argv[1]).glob("*/*/compose.yaml"):
    doc = yaml.safe_load(path.read_text())
    for name, service in doc["services"].items():
        tag = ((service.get("logging") or {}).get("options") or {}).get("tag", "")
        if tag.startswith("container_"):
            assert len(tag) <= 32, f"{path}: {name}: tag is {len(tag)} characters: {tag}"
            count += 1
assert count > 0, "no container tags found"
print(f"ok: {count} tags")
PY
}
