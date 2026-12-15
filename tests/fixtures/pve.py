#!/usr/bin/env python3
"""Write a fake Proxmox cluster for tests/fakes/ssh (pvesh answers).

Usage: python3 tests/fixtures/pve.py OUTDIR [PYTHON-EDIT]
The default cluster: nodes pve-a/pve-b/pve-c, guests 201 (lxc, pve-a),
202 (lxc, pve-b), 203 (qemu, pve-c), one job per node pinned to it with an
explicit VMID list, one shared NFS backup storage per node plus node-local
`local`, and a fresh archive for every guest on its node's shared storage.
PYTHON-EDIT is exec'd with `d` (path -> data), `now`, `arch(vmid, age_h)`.
"""
import json, os, sys, time

now = int(time.time())
NODES = ["pve-a", "pve-b", "pve-c"]
GUESTS = [(201, "lxc", "pve-a", "app-a"), (202, "lxc", "pve-b", "app-b"), (203, "qemu", "pve-c", "vm-c")]


def arch(vmid, age_h, kind="lxc"):
    t = now - int(age_h * 3600)
    return {"vmid": vmid, "ctime": t, "content": "backup",
            "volid": f"store:backup/vzdump-{kind}-{vmid}-{t}.tar.zst"}


d = {
    "/nodes": [{"node": n, "status": "online"} for n in NODES],
    "/cluster/resources": [{"vmid": v, "type": k, "node": n, "name": name, "status": "running"}
                           for v, k, n, name in GUESTS],
    "/cluster/backup": [{"id": f"daily-{n}", "enabled": 1, "node": n,
                         "vmid": ",".join(str(v) for v, _, gn, _ in GUESTS if gn == n)}
                        for n in NODES],
}
for n in NODES:
    d[f"/nodes/{n}/storage"] = ([{"storage": f"syn-{m}", "shared": 1, "active": 1, "enabled": 1}
                                 for m in NODES]
                                + [{"storage": "local", "shared": 0, "active": 1, "enabled": 1}])
    d[f"/nodes/{n}/storage/local/content"] = []
    d[f"/nodes/{n}/storage/syn-{n}/content"] = []
for v, k, n, _ in GUESTS:
    d[f"/nodes/{n}/storage/syn-{n}/content"].append(arch(v, 2, k))
# Shared storages read the same data from every node.
for n in NODES:
    for m in NODES:
        d[f"/nodes/{n}/storage/syn-{m}/content"] = d[f"/nodes/{m}/storage/syn-{m}/content"]

if len(sys.argv) > 2:
    exec(sys.argv[2])
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for path, data in d.items():
    with open(os.path.join(out, path.replace("/", "_") + ".json"), "w") as f:
        json.dump(data, f)
