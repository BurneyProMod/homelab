#!/usr/bin/env python3
"""Quiesce k3s workloads for a backup, restore them, and hold the cluster's
maintenance lock. Used by backup-app-data.sh and deploy-k8s.sh.

    k3s_maintenance.py --kubectl "CMD" [options] COMMAND

--kubectl is the kubectl command line, e.g. "ssh -o BatchMode=yes u@host sudo
kubectl" or "kubectl --context homelab". Every argument this tool adds is a
plain word; patches and manifests go on stdin, so no shell quoting is needed.

Commands (exit codes):
  ready                   the API server answers /readyz (0 yes, 2 no)
  lease-acquire HOLDER    take kube-system/homelab-maintenance (0 taken, 75
                          held by someone else, 2 error); --duration, --wait
  lease-release HOLDER    give it back if HOLDER holds it (0, 2 error)
  quiesce                 scale down / suspend, wait until no pod mounts a PVC
                          (0 safe to copy; 1 not safe, every change undone;
                          3 not safe and some changes could not be undone)
  restore                 undo what a quiesce did (0 done; 1 needs attention)
  pending                 list what a quiesce left marked (0 none, 1 some)

State lives on the objects themselves, never in a local file:
  Deployment/StatefulSet  annotation homelab.burney.network/backup-replicas=<n>
  CronJob/active Job      annotation homelab.burney.network/backup-suspended=true

Each change is one JSON patch whose "test" operations make it atomic: marking
and scaling happen in the same request, and the request fails, changing
nothing, if the object changed since it was read. A failed precondition is
never taken to mean the change was intentional: quiesce stops and undoes what
it did; restore leaves a workload whose count someone else changed as it is,
keeps the mark and reports it for a decision.

Left alone: workloads already at 0 replicas, suspended CronJobs and Jobs,
Jobs that are finished or mount no PVC, and every namespace not listed.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import shlex
import socket
import subprocess
import sys
import time

DOMAIN = "homelab.burney.network"
REPLICAS = f"{DOMAIN}/backup-replicas"
SUSPENDED = f"{DOMAIN}/backup-suspended"
LEASE_NS, LEASE_NAME = "kube-system", "homelab-maintenance"


def ptr(key: str) -> str:
    """JSON pointer for an annotation key (RFC 6901: "/" is "~1")."""
    return "/metadata/annotations/" + key.replace("~", "~0").replace("/", "~1")


class Kube:
    def __init__(self, cmd: str):
        self.cmd = shlex.split(cmd)

    def run(self, *args: str, stdin: str | None = None) -> subprocess.CompletedProcess:
        # No stdin unless we send something: ssh would otherwise read the caller's.
        return subprocess.run([*self.cmd, *args], input=stdin, capture_output=True, text=True,
                              stdin=None if stdin is not None else subprocess.DEVNULL)

    def get(self, *args: str) -> dict:
        r = self.run("get", *args, "-o", "json")
        if r.returncode != 0:
            raise KubeError(f"kubectl get {' '.join(args)}: {r.stderr.strip()}")
        return json.loads(r.stdout)

    def patch(self, kind: str, ns: str, name: str, ops: list[dict]) -> str | None:
        """Apply a JSON patch; None on success, kubectl's error otherwise."""
        r = self.run("patch", kind, name, "-n", ns, "--type=json", "--patch-file=/dev/stdin",
                     stdin=json.dumps(ops))
        return None if r.returncode == 0 else (r.stderr.strip() or f"exit {r.returncode}")


class KubeError(Exception):
    pass


def ident(o: dict) -> str:
    m = o["metadata"]
    return f"{m['namespace']}/{o['kind']}/{m['name']}"


def mounts_pvc(pod_spec: dict) -> bool:
    return any("persistentVolumeClaim" in v for v in pod_spec.get("volumes") or [])


def job_active(j: dict) -> bool:
    st = j.get("status") or {}
    done = any(c.get("type") in ("Complete", "Failed") and c.get("status") == "True"
               for c in st.get("conditions") or [])
    return not done


def objects(k: Kube, namespaces: list[str]) -> list[dict]:
    out = []
    for ns in namespaces:
        out += k.get("deployments,statefulsets,cronjobs,jobs", "-n", ns)["items"]
    return out


def annotations(o: dict) -> dict:
    return o["metadata"].get("annotations") or {}


def marked(objs: list[dict]) -> list[dict]:
    return [o for o in objs if REPLICAS in annotations(o) or SUSPENDED in annotations(o)]


# ── quiesce ──────────────────────────────────────────────────────────────────
def quiesce_patch(o: dict) -> list[dict] | None:
    """The patch that marks and stops o, or None if o is left alone."""
    kind, spec = o["kind"], o.get("spec") or {}
    if kind in ("Deployment", "StatefulSet"):
        n = spec.get("replicas", 1)
        if n == 0:
            return None
        change = [{"op": "add", "path": ptr(REPLICAS), "value": str(n)},
                  {"op": "replace", "path": "/spec/replicas", "value": 0}]
    elif kind == "CronJob":
        if spec.get("suspend") is True:
            return None
        change = [{"op": "add", "path": ptr(SUSPENDED), "value": "true"},
                  {"op": "add", "path": "/spec/suspend", "value": True}]
    elif kind == "Job":
        if spec.get("suspend") is True or not job_active(o) or not mounts_pvc(spec["template"]["spec"]):
            return None
        change = [{"op": "add", "path": ptr(SUSPENDED), "value": "true"},
                  {"op": "add", "path": "/spec/suspend", "value": True}]
    else:
        return None
    ops = [{"op": "test", "path": "/metadata/resourceVersion", "value": o["metadata"]["resourceVersion"]}]
    if "annotations" not in o["metadata"]:
        ops.append({"op": "add", "path": "/metadata/annotations", "value": {}})
    return ops + change


def pvc_pods(k: Kube, namespaces: list[str]) -> list[str]:
    """Pods that are not finished and mount a PVC: anything that may write."""
    out = []
    for ns in namespaces:
        for p in k.get("pods", "-n", ns)["items"]:
            if (p.get("status") or {}).get("phase") in ("Succeeded", "Failed"):
                continue
            if mounts_pvc(p.get("spec") or {}):
                out.append(f"{ns}/{p['metadata']['name']}")
    return out


def quiesce(k: Kube, a) -> int:
    try:
        left = marked(objects(k, a.namespaces))
    except KubeError as e:
        print(f"cannot read workloads, nothing changed: {e}")
        return 1
    if left:
        print(f"{len(left)} object(s) still marked by an earlier run; restoring them first")
        if restore(k, a) != 0:
            print("earlier run's changes need attention; not quiescing")
            return 3
    try:
        objs = objects(k, a.namespaces)
    except KubeError as e:
        print(f"cannot read workloads, nothing changed: {e}")
        return 1

    for o in objs:
        ops = quiesce_patch(o)
        if ops is None:
            continue
        err = k.patch(o["kind"].lower(), o["metadata"]["namespace"], o["metadata"]["name"], ops)
        if err:
            print(f"{ident(o)}: not changed ({err}); undoing this run's changes")
            return 1 if restore(k, a) == 0 else 3
        print(f"{ident(o)}: {'scaled to 0' if o['kind'] in ('Deployment', 'StatefulSet') else 'suspended'}")

    deadline = time.monotonic() + a.wait
    while True:
        try:
            busy = pvc_pods(k, a.namespaces)
        except KubeError as e:
            busy = [f"(cannot list pods: {e})"]
        if not busy:
            print("no pod mounts a PVC: safe to copy")
            return 0
        if time.monotonic() >= deadline:
            print(f"still running after {a.wait}s: {' '.join(busy)}; undoing this run's changes")
            return 1 if restore(k, a) == 0 else 3
        time.sleep(a.poll)


# ── restore ──────────────────────────────────────────────────────────────────
DONE, FAILED, ATTENTION = "done", "failed", "attention"


def restore_one(k: Kube, o: dict) -> tuple[str, str]:
    """Undo the mark on o: (DONE, ""), (FAILED, why) when a request failed
    (worth reading the object again), or (ATTENTION, why) when a person must
    decide."""
    ann, spec = annotations(o), o.get("spec") or {}
    kind, ns, name = o["kind"].lower(), o["metadata"]["namespace"], o["metadata"]["name"]
    if REPLICAS in ann:
        want, now = ann[REPLICAS], spec.get("replicas", 1)
        if not want.isdigit():
            return ATTENTION, f"annotation {REPLICAS}={want!r} is not a count; left as is"
        mark = [{"op": "test", "path": ptr(REPLICAS), "value": want},
                {"op": "remove", "path": ptr(REPLICAS)}]
        if now == 0:
            err = k.patch(kind, ns, name, [{"op": "test", "path": "/spec/replicas", "value": 0},
                                           {"op": "replace", "path": "/spec/replicas", "value": int(want)}] + mark)
            return (FAILED, f"could not scale back to {want}: {err}") if err else (DONE, "")
        if now == int(want):
            err = k.patch(kind, ns, name, [{"op": "test", "path": "/spec/replicas", "value": now}] + mark)
            return (FAILED, f"could not clear the mark: {err}") if err else (DONE, "")
        return ATTENTION, (f"replicas changed to {now} during the backup (it set 0; original {want}). "
                           f"Left as is. Decide, then: kubectl -n {ns} annotate {kind} {name} {REPLICAS}-")
    if SUSPENDED in ann:
        ops = [{"op": "test", "path": ptr(SUSPENDED), "value": ann[SUSPENDED]},
               {"op": "remove", "path": ptr(SUSPENDED)}]
        if spec.get("suspend") is True:
            ops = [{"op": "test", "path": "/spec/suspend", "value": True},
                   {"op": "replace", "path": "/spec/suspend", "value": False}] + ops
        err = k.patch(kind, ns, name, ops)
        return (FAILED, f"could not resume: {err}") if err else (DONE, "")
    return DONE, ""


def restore(k: Kube, a) -> int:
    rc = 0
    try:
        todo = marked(objects(k, a.namespaces))
    except KubeError as e:
        print(f"RESTORE NOT DONE, cannot read workloads: {e}")
        return 1
    for o in todo:
        result, why = restore_one(k, o)
        if result == FAILED:
            # The request failed (API error, or the object changed under us):
            # read it again and decide once more from what is there; never guess.
            try:
                o = k.get(o["kind"].lower(), o["metadata"]["name"], "-n", o["metadata"]["namespace"])
                result, again = restore_one(k, o)
                why = f"{why}; then: {again}" if again else why
            except KubeError as e:
                why = f"{why}; re-read failed: {e}"
        if result == DONE:
            print(f"{ident(o)}: restored")
        else:
            print(f"NEEDS ATTENTION {ident(o)}: {why}")
            rc = 1
    return rc


def pending(k: Kube, a) -> int:
    try:
        todo = marked(objects(k, a.namespaces))
    except KubeError as e:
        print(f"cannot read workloads: {e}")
        return 2
    for o in todo:
        ann = annotations(o)
        print(f"{ident(o)}: {REPLICAS}={ann[REPLICAS]}" if REPLICAS in ann else f"{ident(o)}: suspended by a backup")
    return 1 if todo else 0


# ── lease ────────────────────────────────────────────────────────────────────
def now_micro() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def lease_doc(holder: str, duration: int, rv: str | None = None) -> str:
    meta = {"name": LEASE_NAME, "namespace": LEASE_NS}
    if rv:
        meta["resourceVersion"] = rv   # replace only if nobody changed it since we read it
    return json.dumps({"apiVersion": "coordination.k8s.io/v1", "kind": "Lease", "metadata": meta,
                       "spec": {"holderIdentity": holder, "leaseDurationSeconds": duration,
                                "acquireTime": now_micro(), "renewTime": now_micro()}})


def lease_expired(spec: dict) -> bool:
    t = spec.get("renewTime") or spec.get("acquireTime")
    if not t:
        return True
    start = dt.datetime.strptime(t.replace("Z", "+0000"), "%Y-%m-%dT%H:%M:%S.%f%z")
    return dt.datetime.now(dt.timezone.utc) > start + dt.timedelta(seconds=spec.get("leaseDurationSeconds") or 0)


def lease_acquire(k: Kube, a) -> int:
    deadline = time.monotonic() + a.wait
    while True:
        r = k.run("create", "-f", "-", stdin=lease_doc(a.holder, a.duration))
        if r.returncode == 0:
            print(f"lease {LEASE_NS}/{LEASE_NAME} taken by {a.holder}")
            return 0
        if "AlreadyExists" not in r.stderr:
            print(f"cannot take the lease: {r.stderr.strip()}")
            return 2
        try:
            cur = k.get("lease", LEASE_NAME, "-n", LEASE_NS)
            spec = cur.get("spec") or {}
        except KubeError as e:
            if "NotFound" not in str(e):
                print(f"cannot read the lease: {e}")
                return 2
            cur, spec = None, {}   # released between our create and get
        if cur and spec.get("holderIdentity") == a.holder:
            print(f"lease already held by {a.holder}")
            return 0
        if cur and lease_expired(spec):
            r = k.run("replace", "-f", "-", stdin=lease_doc(a.holder, a.duration, cur["metadata"]["resourceVersion"]))
            if r.returncode == 0:
                print(f"lease taken over from {spec.get('holderIdentity')!r} (expired) by {a.holder}")
                return 0
        if time.monotonic() >= deadline:
            print(f"cluster maintenance lock held by {spec.get('holderIdentity')!r} since "
                  f"{spec.get('acquireTime')} (for {spec.get('leaseDurationSeconds')}s); try later")
            return 75
        time.sleep(a.poll)


def lease_release(k: Kube, a) -> int:
    try:
        cur = k.get("lease", LEASE_NAME, "-n", LEASE_NS)
    except KubeError as e:
        if "NotFound" in str(e):
            print("lease not held")
            return 0
        print(f"cannot read the lease: {e}")
        return 2
    holder = (cur.get("spec") or {}).get("holderIdentity")
    if holder != a.holder:
        print(f"lease held by {holder!r}, not {a.holder!r}: left in place")
        return 0
    r = k.run("delete", "lease", LEASE_NAME, "-n", LEASE_NS)
    if r.returncode != 0:
        print(f"cannot release the lease: {r.stderr.strip()}")
        return 2
    print(f"lease released by {a.holder}")
    return 0


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--kubectl", required=True)
    p.add_argument("--namespaces", default="default,tools", type=lambda s: s.split(","))
    p.add_argument("--wait", type=int, default=180, help="seconds to wait for pods / for the lease")
    p.add_argument("--poll", type=float, default=5)
    p.add_argument("--duration", type=int, default=7200, help="lease duration in seconds")
    p.add_argument("command", choices=["ready", "quiesce", "restore", "pending", "lease-acquire", "lease-release"])
    p.add_argument("holder", nargs="?", default=f"{socket.gethostname()}")
    a = p.parse_args(argv)
    k = Kube(a.kubectl)
    if a.command == "ready":
        return 0 if k.run("get", "--raw", "/readyz").returncode == 0 else 2
    return {"quiesce": quiesce, "restore": restore, "pending": pending,
            "lease-acquire": lease_acquire, "lease-release": lease_release}[a.command](k, a)


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    sys.exit(main(sys.argv[1:]))
