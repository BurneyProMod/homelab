#!/usr/bin/env python3
"""Fake `kubectl` for tests: a tiny API server kept in $SANDBOX/k3s.json.

Behaviour copied from k3s v1.36 (checked against rancher/k3s, see
tests/integration/k3s.sh): a JSON patch with a failing "test" changes nothing
and fails with "The request is invalid"; create of an existing object fails
with "(AlreadyExists)"; get of a missing one with "(NotFound)"; replace with a
stale resourceVersion fails with "(Conflict)".

Seeded from $SANDBOX/k3s.state (tests/lib.sh k3s_state) on first use, lines:
  <ns> Deployment|StatefulSet <name> <replicas>
  <ns> CronJob <name> suspended|active
  <ns> Job <name> active|done|suspended [nopvc]
Any line may end in "noann": the object has no metadata.annotations at all.

Failure switches (files in $SANDBOX):
  fail-readyz          /readyz fails
  fail-get-<ns>        reading that namespace fails
  fail-patch-<name>    patching that object fails, nothing changes; if the
                       file holds N, the next N patches succeed first
  concurrent-<name>    holds N: just before the next patch of <name>, someone
                       else sets its replicas to N (the file is then removed)
  pods-stuck           a pod mounting a PVC never goes away
"""
import json
import os
import sys

S = os.environ["SANDBOX"]
STATE = f"{S}/k3s.json"
args = sys.argv[1:]


def die(msg, rc=1):
    print(msg, file=sys.stderr)
    sys.exit(rc)


def flag(name):
    return os.path.exists(f"{S}/{name}")


def load():
    if os.path.exists(STATE):
        return json.load(open(STATE))
    st = {"rv": 100, "objects": [], "leases": {}}
    for line in open(f"{S}/k3s.state") if os.path.exists(f"{S}/k3s.state") else []:
        f = line.split()
        if not f:
            continue
        ns, kind, name, val = f[:4]
        st["rv"] += 1
        o = {"apiVersion": "apps/v1", "kind": kind, "metadata": {
            "name": name, "namespace": ns, "resourceVersion": str(st["rv"]),
            "annotations": {"kubectl.kubernetes.io/last-applied-configuration": "{}"}}}
        pvc = [{"name": "data", "persistentVolumeClaim": {"claimName": f"{name}-data"}}]
        tmpl = {"spec": {"volumes": [] if "nopvc" in f else pvc}}
        if kind in ("Deployment", "StatefulSet"):
            o["spec"] = {"replicas": int(val), "template": tmpl}
        elif kind == "CronJob":
            o["apiVersion"] = "batch/v1"
            o["spec"] = {"suspend": val == "suspended", "jobTemplate": {"spec": {"template": tmpl}}}
        elif kind == "Job":
            o["apiVersion"] = "batch/v1"
            o["spec"] = {"suspend": val == "suspended", "template": tmpl}
            o["status"] = {"conditions": [{"type": "Complete", "status": "True"}]} if val == "done" else {"active": 1}
        if "noann" in f:
            del o["metadata"]["annotations"]
        st["objects"].append(o)
    return st


def save(st):
    tmp = STATE + ".tmp"
    json.dump(st, open(tmp, "w"), indent=1)
    os.replace(tmp, STATE)


def opt(name, default=None):
    return args[args.index(name) + 1] if name in args else default


def pods(st, ns):
    out = []
    for o in st["objects"]:
        m, spec = o["metadata"], o.get("spec") or {}
        if m["namespace"] != ns:
            continue
        if o["kind"] in ("Deployment", "StatefulSet"):
            n, vols = spec.get("replicas", 1), spec["template"]["spec"]["volumes"]
        elif o["kind"] == "Job" and not spec.get("suspend") and "active" in (o.get("status") or {}):
            n, vols = 1, spec["template"]["spec"]["volumes"]
        else:
            continue
        out += [{"metadata": {"name": f"{m['name']}-{i}"}, "status": {"phase": "Running"},
                 "spec": {"volumes": vols}} for i in range(n)]
    if flag("pods-stuck") and ns == "default":
        out.append({"metadata": {"name": "stuck-0"}, "status": {"phase": "Running"},
                    "spec": {"volumes": [{"persistentVolumeClaim": {"claimName": "x"}}]}})
    return out


def pointer(path):
    return [p.replace("~1", "/").replace("~0", "~") for p in path.lstrip("/").split("/")]


def apply_patch(doc, ops):
    for op in ops:
        *parents, last = pointer(op["path"])
        node = doc
        for p in parents:
            if not isinstance(node, dict) or p not in node:
                return False
            node = node[p]
        if op["op"] == "test":
            if node.get(last, object()) != op["value"]:
                return False
        elif op["op"] in ("add", "replace"):
            if op["op"] == "replace" and last not in node:
                return False
            node[last] = op["value"]
        elif op["op"] == "remove":
            if last not in node:
                return False
            del node[last]
    return True


def find(st, kind, ns, name):
    kind = {"deployment": "Deployment", "statefulset": "StatefulSet", "cronjob": "CronJob", "job": "Job"}.get(kind, kind)
    for o in st["objects"]:
        if o["kind"] == kind and o["metadata"]["namespace"] == ns and o["metadata"]["name"] == name:
            return o
    return None


st = load()
if not os.path.exists(STATE):
    save(st)   # seeded from k3s.state: keep it, so later edits by the tests stick
ns = opt("-n", "default")

if args[:3] == ["get", "--raw", "/readyz"]:
    if flag("fail-readyz"):
        die("The connection to the server was refused")
    print("ok")

elif args[0] == "get" and args[1] == "lease":
    lease = st["leases"].get(args[2])
    if lease is None:
        die(f'Error from server (NotFound): leases.coordination.k8s.io "{args[2]}" not found')
    print(json.dumps(lease))

elif args[0] == "get":
    if flag(f"fail-get-{ns}"):
        die(f"Error from server (Forbidden): cannot list in {ns}")
    if args[1] == "pods":
        print(json.dumps({"items": pods(st, ns)}))
    elif "," in args[1]:
        print(json.dumps({"items": [o for o in st["objects"] if o["metadata"]["namespace"] == ns]}))
    else:
        o = find(st, args[1], ns, args[2])
        if o is None:
            die(f'Error from server (NotFound): {args[1]} "{args[2]}" not found')
        print(json.dumps(o))

elif args[0] == "patch":
    kind, name = args[1], args[2]
    o = find(st, kind, ns, name)
    if o is None:
        die(f'Error from server (NotFound): {kind} "{name}" not found')
    if flag(f"fail-patch-{name}"):
        left = open(f"{S}/fail-patch-{name}").read().strip()
        if left and int(left) > 0:
            open(f"{S}/fail-patch-{name}", "w").write(str(int(left) - 1))
        else:
            die("Error from server (InternalError): etcdserver: request timed out")
    if flag(f"concurrent-{name}"):
        o["spec"]["replicas"] = int(open(f"{S}/concurrent-{name}").read())
        st["rv"] += 1
        o["metadata"]["resourceVersion"] = str(st["rv"])
        os.remove(f"{S}/concurrent-{name}")
        save(st)
    new = json.loads(json.dumps(o))
    if not apply_patch(new, json.load(sys.stdin)):
        die("The request is invalid: the server rejected our request due to an error in our request")
    st["rv"] += 1
    new["metadata"]["resourceVersion"] = str(st["rv"])
    st["objects"][st["objects"].index(o)] = new
    save(st)
    print(f"{kind}/{name} patched")

elif args[:3] == ["create", "-f", "-"]:
    doc = json.load(sys.stdin)
    name = doc["metadata"]["name"]
    if name in st["leases"]:
        die(f'Error from server (AlreadyExists): error when creating "STDIN": leases.coordination.k8s.io "{name}" already exists')
    st["rv"] += 1
    doc["metadata"]["resourceVersion"] = str(st["rv"])
    st["leases"][name] = doc
    save(st)

elif args[:3] == ["replace", "-f", "-"]:
    doc = json.load(sys.stdin)
    name = doc["metadata"]["name"]
    cur = st["leases"].get(name)
    if cur is None or doc["metadata"].get("resourceVersion") != cur["metadata"]["resourceVersion"]:
        die(f'Error from server (Conflict): error when replacing "STDIN": Operation cannot be fulfilled on leases.coordination.k8s.io "{name}": the object has been modified')
    st["rv"] += 1
    doc["metadata"]["resourceVersion"] = str(st["rv"])
    st["leases"][name] = doc
    save(st)

elif args[:2] == ["delete", "lease"]:
    if st["leases"].pop(args[2], None) is None:
        die(f'Error from server (NotFound): leases.coordination.k8s.io "{args[2]}" not found')
    save(st)

else:
    die(f"fake kube: unsupported: {' '.join(args)}", 99)
