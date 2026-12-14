#!/usr/bin/env bash
# Unit tests for iac/ansible/roles/compose_stack/filter_plugins (Python).

pyrun() {
  RC=0
  "$REPO_DIR/iac/ansible/.venv/bin/python" -c "
import sys; sys.path.insert(0, '$REPO_DIR/iac/ansible/roles/compose_stack/filter_plugins')
from dotenv import dotenv
from compose_impact import compose_impact, compose_unhealthy, compose_recreated_children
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

test_impact_maps_binds_configs_secrets_and_children() {
  pyrun '
cfg = {"services": {
  "a": {"volumes": [{"type": "bind", "source": "/stg/conf"}, {"type": "volume", "source": "data"}]},
  "b": {"configs": [{"source": "c1"}], "secrets": ["s1"]},
  "kid": {"network_mode": "service:a"},
  "grand": {"network_mode": "service:kid"},
  "abs": {"volumes": [{"type": "bind", "source": "/live/x/y"}]},
  "out": {"volumes": [{"type": "bind", "source": "/elsewhere"}]},
  "img": {"build": {"context": "/stg/img"}}},
  "configs": {"c1": {"file": "/stg/c1.ini"}},
  "secrets": {"s1": {"file": "/live/s/k"}}}
r = compose_impact(cfg, ["conf/x", "c1.ini", "s/k", "x/y/z", "img/Dockerfile", "README"], "/stg", "/live")
assert r["restart"] == ["a", "kid", "grand", "abs", "b"], r
assert r["build"] == ["img"] and r["unmapped"] == ["README"], r
r = compose_impact(cfg, ["conf/x"], "/stg", "/live", existing=["kid"])
assert r["restart"] == ["kid"], r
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
assert compose_unhealthy(ps, cfg, only=["db"]) == []
assert compose_unhealthy("[" + ps.replace("\n", ",") + "]", cfg, ignore=["web", "new"]) == []
before = json.dumps({"Service": "p", "ID": "old"}) + "\n" + json.dumps({"Service": "c", "ID": "k"})
after = json.dumps({"Service": "p", "ID": "new"}) + "\n" + json.dumps({"Service": "c", "ID": "k"})
assert compose_recreated_children(before, after, {"p": ["c", "fresh"]}) == ["c"]
assert compose_recreated_children(before, before, {"p": ["c"]}) == []
'
  assert_eq "$RC" 0 "$(cat "$SANDBOX/py.log")"
}
