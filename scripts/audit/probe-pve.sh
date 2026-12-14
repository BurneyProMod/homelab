#!/usr/bin/env bash
# Read-only Proxmox cluster probe. Run as root on one node. JSON per section.
sec(){ echo "### $1"; }
sec version;      pveversion
sec cluster;      pvesh get /cluster/status --output-format json
sec resources;    pvesh get /cluster/resources --output-format json
sec ha;           pvesh get /cluster/ha/resources --output-format json
sec storage;      pvesh get /storage --output-format json
sec jobs;         cat /etc/pve/jobs.cfg 2>/dev/null
sec vzdump_conf;  grep -vE '^\s*(#|$)' /etc/vzdump.conf
for n in $(pvesh get /nodes --output-format json | python3 -c 'import json,sys;print(" ".join(x["node"] for x in json.load(sys.stdin)))'); do
  sec "node $n"; pvesh get /nodes/$n/status --output-format json
  sec "network $n"; pvesh get /nodes/$n/network --output-format json
  for t in lxc qemu; do
    for id in $(pvesh get /nodes/$n/$t --output-format json | python3 -c 'import json,sys;print(" ".join(str(x["vmid"]) for x in json.load(sys.stdin)))'); do
      sec "config $t $id $n"; pvesh get /nodes/$n/$t/$id/config --output-format json
    done
  done
done
