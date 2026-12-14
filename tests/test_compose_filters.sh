#!/usr/bin/env bash
# Unit tests for iac/ansible/roles/compose_stack/filter_plugins (Python).

pyrun() {
  RC=0
  "$REPO_DIR/iac/ansible/.venv/bin/python" -c "
import sys; sys.path.insert(0, '$REPO_DIR/iac/ansible/roles/compose_stack/filter_plugins')
from dotenv import dotenv
from compose_changes import (compose_restarts, compose_declaration_errors, compose_model_changes,
    compose_unhealthy, compose_services)
$1" > "$SANDBOX/py.log" 2>&1 || RC=$?
}

test_dotenv_semantics() {
  pyrun '
t = """# comment

export A=1
B = two words   # inline
C=a#b
D='"'"'lit $x # y'"'"'
E="x\\ny \\"q\\""
F="multi
line"
G=
"""
d = dotenv(t)
assert d == {"A": "1", "B": "two words", "C": "a#b", "D": "lit $x # y", "E": "x\ny \"q\"", "F": "multi\nline", "G": ""}, d
'
  assert_eq "$RC" 0 "$(cat "$SANDBOX/py.log")"
}

test_dotenv_errors_never_show_values() {
  for bad in 'K=$HOME' 'K="${X}"' "K='open" 'K="open' '1K=v' 'noequals' 'K="a" tail'; do
    pyrun "
try:
    dotenv('''$bad''')
except Exception as e:
    print(e); sys.exit(3)
"
    assert_eq "$RC" 3 "accepted: $bad"
    assert_file_lacks "$SANDBOX/py.log" "HOME"
    assert_file_lacks "$SANDBOX/py.log" "open"
  done
}

test_restarts_come_only_from_declarations() {
  pyrun '
raw = {"services": {
  "a": {"volumes": ["./conf:/c"], "x-homelab-on-change": {"restart": ["conf/", "./top.ini"]}},
  "b": {"volumes": ["./b.ini:/b.ini"]},
  "img": {"build": {"context": "./img"}},
  "dot": {"build": "."},
  "kid": {"network_mode": "service:a"}},
  "x-homelab-no-restart": ["README.md", "docs/"]}
r = compose_restarts(raw, ["conf/x", "top.ini", "b.ini", "img/Dockerfile", "README.md", "docs/a", "conff"])
# b mounts b.ini but declares nothing: undeclared, not inferred. "." builds
# from the whole directory, so with it every file counts as a build input.
assert r == {"restart": ["a"], "build": ["dot", "img"], "undeclared": []}, r
del raw["services"]["dot"]
r = compose_restarts(raw, ["conf/x", "b.ini", "conff", "img/Dockerfile"])
assert r == {"restart": ["a"], "build": ["img"], "undeclared": ["b.ini", "conff"]}, r
assert compose_declaration_errors(raw) == []
bad = {"services": {"a": {"x-homelab-on-change": {"reload": ["x"]}}, "b": {"x-homelab-on-change": {"restart": "x"}}},
       "x-homelab-no-restart": "README.md"}
assert len(compose_declaration_errors(bad)) == 3, compose_declaration_errors(bad)
'
  assert_eq "$RC" 0 "$(cat "$SANDBOX/py.log")"
}

test_model_changes_name_services_never_values() {
  pyrun '
before = {"services": {"a": {"image": "x:1", "environment": {"K": "old-secret"}, "volumes": [{"source": "/live/c"}]},
                       "b": {"image": "y:1"}, "gone": {"image": "z"}}}
after = {"services": {"a": {"image": "x:1", "environment": {"K": "new-secret"}, "volumes": [{"source": "/stg/c"}]},
                      "b": {"image": "y:2", "ports": ["1:1"]}, "new": {"image": "n"}}}
r = compose_model_changes(before, after, "/stg", "/live")
assert r == {"image": ["b"], "environment": ["a"], "other": ["b"], "new": ["new"], "removed": ["gone"]}, r
assert "secret" not in repr(r)
assert compose_model_changes({}, after)["new"] == ["a", "b", "new"]
'
  assert_eq "$RC" 0 "$(cat "$SANDBOX/py.log")"
}

test_unhealthy_rules() {
  pyrun '
import json
cfg = {"services": {"web": {}, "init": {"restart": "no"}, "job": {"profiles": ["x"]}, "db": {}, "new": {}}}
ps = "\n".join(json.dumps(r) for r in [
  {"Service": "web", "State": "running", "Health": "starting", "ID": "1"},
  {"Service": "init", "State": "exited", "ExitCode": 0, "Health": "", "ID": "2"},
  {"Service": "db", "State": "running", "Health": "", "ID": "3"}])
assert compose_unhealthy(ps, cfg) == ["new: no container", "web: starting"], compose_unhealthy(ps, cfg)
assert compose_unhealthy("[" + ps.replace("\n", ",") + "]", cfg, ignore=["web", "new"]) == []
assert compose_services(ps) == ["db", "init", "web"]
'
  assert_eq "$RC" 0 "$(cat "$SANDBOX/py.log")"
}
