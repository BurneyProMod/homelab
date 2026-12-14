#!/usr/bin/env python3
"""Fake `docker` for tests/test_compose_stack.sh. Never touches a daemon.

State: $SANDBOX/containers.json {service: {ID, State, Health, hash, project}}.
  compose ... config --quiet           fails on BROKEN or a missing ${VAR:?}
  compose ... config --format json     model with resolved bind/build paths
  compose -f F ps -a --format json     JSON lines from the state
  compose -f F up -d [...]             (re)creates services whose definition
                                       changed (service-level x- fields do not
                                       count, as in Compose), all with
                                       --force-recreate, built ones with --build;
                                       a network_mode: service:X child is
                                       recreated with X (Compose v5.8.1)
  compose -f F restart SVC...
  ps -a --filter label=...project=P    service names (+ $SANDBOX/orphans)
Health: service S is "unhealthy" while any file in its project directory
contains the text in $SANDBOX/unhealthy-S. Failures: $SANDBOX/fail-up,
$SANDBOX/fail-restart-S, $SANDBOX/fail-ps (compose ps).
"""
import hashlib, json, os, re, sys, uuid
import yaml

S = os.environ["SANDBOX"]
STATE = os.path.join(S, "containers.json")
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write("docker " + " ".join(sys.argv[1:]) + "\n")


def load_state():
    return json.load(open(STATE)) if os.path.exists(STATE) else {}


def save_state(st):
    json.dump(st, open(STATE, "w"))


def dotenv(d):
    env = {}
    p = os.path.join(d, ".env")
    if os.path.exists(p):
        for line in open(p):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k] = v
    return env


def interpolate(text, env):
    def sub(m):
        name, op, msg = m.group(1), m.group(2), m.group(3)
        if name in env:
            return env[name]
        if op == ":?":
            sys.exit(f"error while interpolating: required variable {name} is missing a value: {msg}")
        return msg if op == ":-" else ""
    return re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(:\?|:-)([^}]*))?\}", sub, text)


def model(path, project_dir, project=None):
    text = open(path).read()
    if "BROKEN" in text:
        sys.exit("validating compose.yaml: services.web additional property BROKEN not allowed")
    doc = yaml.safe_load(interpolate(text, dotenv(project_dir))) or {}
    absd = lambda p: os.path.normpath(os.path.join(project_dir, p))
    out = {"name": project or doc.get("name") or os.path.basename(project_dir), "services": {}}
    for name, svc in (doc.get("services") or {}).items():
        svc = {k: v for k, v in (svc or {}).items() if not k.startswith("x-")}
        vols = []
        for v in svc.get("volumes") or []:
            src, dst = v.split(":")[:2]
            if src.startswith((".", "/")):
                vols.append({"type": "bind", "source": absd(src), "target": dst})
            else:
                vols.append({"type": "volume", "source": src, "target": dst})
        if vols:
            svc["volumes"] = vols
        if "build" in svc:
            b = svc["build"] if isinstance(svc["build"], dict) else {"context": svc["build"]}
            svc["build"] = dict(b, context=absd(b.get("context", ".")))
        out["services"][name] = svc
    for top in ("configs", "secrets"):
        if doc.get(top):
            out[top] = {k: {"file": absd(v["file"])} for k, v in doc[top].items()}
    return out


def svc_hash(svc):
    return hashlib.sha256(json.dumps(svc, sort_keys=True).encode()).hexdigest()


def health(name, project_dir):
    marker_file = os.path.join(S, f"unhealthy-{name}")
    if not os.path.exists(marker_file):
        return "healthy"
    marker = open(marker_file).read().strip()
    for root, _, files in os.walk(project_dir):
        for f in files:
            try:
                if marker in open(os.path.join(root, f)).read():
                    return "unhealthy"
            except (UnicodeDecodeError, OSError):
                pass
    return "healthy"


args = sys.argv[1:]
if args[:1] == ["ps"]:
    proj = next(a.rsplit("=", 1)[1] for a in args if a.startswith("label=com.docker.compose.project="))
    for name, c in load_state().items():
        if c["project"] == proj:
            print(name)
    if os.path.exists(os.path.join(S, "orphans")):
        print(open(os.path.join(S, "orphans")).read().strip())
    sys.exit(0)

assert args[0] == "compose", args
args = args[1:]
project = project_dir = compose_file = None
while args and args[0].startswith("-"):
    flag, val, args = args[0], args[1], args[2:]
    if flag == "-p":
        project = val
    elif flag == "--project-directory":
        project_dir = val
    elif flag == "-f":
        compose_file = val
project_dir = project_dir or os.path.dirname(compose_file)
cmd, rest = args[0], args[1:]

if cmd == "config":
    m = model(compose_file, project_dir, project)
    if "--format" in rest:
        print(json.dumps(m))
    sys.exit(0)

if not os.path.exists(compose_file):
    sys.exit(f"open {compose_file}: no such file or directory")
m = model(compose_file, project_dir)
st = load_state()

if cmd == "ps":
    if os.path.exists(os.path.join(S, "fail-ps")):
        sys.exit("Cannot connect to the Docker daemon")
    for name, c in st.items():
        if c["project"] == m["name"] and name in m["services"]:
            print(json.dumps({"Service": name, "ID": c["ID"], "State": c["State"],
                              "Health": health(name, project_dir), "ExitCode": 0}))
    sys.exit(0)

if cmd == "up":
    if os.path.exists(os.path.join(S, "fail-up")):
        sys.exit("Error response from daemon: failed to create container")
    targets = [a for a in rest if not a.startswith("-")]
    recreated = set()
    for name, svc in m["services"].items():
        if targets and name not in targets:
            continue
        h = svc_hash(svc)
        c = st.get(name)
        force = "--force-recreate" in rest or ("--build" in rest and "build" in svc)
        if c is None or c["hash"] != h or force:
            recreated.add(name)
    for name, svc in m["services"].items():
        parent = str(svc.get("network_mode", ""))
        if parent.startswith("service:") and parent.split(":", 1)[1] in recreated:
            recreated.add(name)
    for name in recreated:
        st[name] = {"ID": uuid.uuid4().hex[:12], "State": "running",
                    "hash": svc_hash(m["services"][name]), "project": m["name"]}
    if "--remove-orphans" in rest and os.path.exists(os.path.join(S, "orphans")):
        os.remove(os.path.join(S, "orphans"))
    save_state(st)
    sys.exit(0)

if cmd == "restart":
    for name in rest:
        if os.path.exists(os.path.join(S, f"fail-restart-{name}")):
            sys.exit(f"Error: cannot restart {name}")
    sys.exit(0)

sys.exit(f"fake docker: unsupported: {cmd}")
