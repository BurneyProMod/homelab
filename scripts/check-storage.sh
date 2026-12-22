#!/usr/bin/env bash
# Storage health, read-only: the failures that hid CT 113's corruption for 30
# days (homelab-review.txt) and a NAS mount that silently goes missing.
#
# On each Proxmox node (proxmox_cluster.nodes in inventory/hosts.yml), over SSH:
#   - every storage in `pvesm status` is active
#   - every running container's root filesystem reads "clean" (dumpe2fs -h);
#     "clean with errors" is what CT 113 showed after the 2026-11-11 power cut
#   - the kernel logged no ext4 error and no read-only remount in the last 25 h
#     (container root filesystems are mounted by the node's own kernel)
# A node whose NAS mount hangs (hard NFS behind systemd automount) times out
# and counts as "could not check".
#
# Not covered: filesystems inside VMs (the k3s nodes); their host sees a disk.
# burndev's /mnt/syn is covered by the syslog and ha-backup checks, which read it.
#
# Exit: 0 all ok, 1 a finding, 2 a node or the inventory could not be read.
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="${HOMELAB_INVENTORY_DIR:-$REPO_DIR/inventory}"

# A command that fails prints "error <what>": no answer is not a clean answer.
# pvesm counts as failed when it lists no storage (every node has "local");
# its exit status alone could also mean an inactive storage, which is a finding.
read -r -d '' FACTS <<'SH'
storages="$(pvesm status 2>/dev/null | awk 'NR > 1 {print "storage", $1, $3}')"
[ -n "$storages" ] && echo "$storages" || echo "error pvesm status listed no storage"
if cts="$(pct list 2>/dev/null)"; then
  for id in $(awk 'NR > 1 && $2 == "running" {print $1}' <<< "$cts"); do
    vol="$(pct config "$id" | sed -n 's/^rootfs: \([^,]*\).*/\1/p')"
    path="$(pvesm path "$vol" 2>/dev/null)"
    state="$(dumpe2fs -h "$path" 2>/dev/null | sed -n 's/^Filesystem state: *//p')"
    echo "rootfs $id ${state:-unreadable}"
  done
else
  echo "error pct list failed"
fi
if kernel="$(journalctl -k --since -25h --no-pager -o short-iso 2>/dev/null)"; then
  grep -E 'EXT4-fs error|Remounting filesystem read-only' <<< "$kernel" | sed 's/^/kernel /'
else
  echo "error journalctl failed"
fi
echo end
SH

mapfile -t NODES < <(python3 - "$INV/hosts.yml" <<'PY'
import sys, yaml
print("\n".join((yaml.safe_load(open(sys.argv[1])).get("proxmox_cluster") or {}).get("nodes") or []))
PY
)
[ "${#NODES[@]}" -gt 0 ] && [ -n "${NODES[0]}" ] || { echo "ERROR no proxmox_cluster.nodes in $INV/hosts.yml"; exit 2; }

findings=0 errors=0
for node in "${NODES[@]}"; do
  out="$(timeout 120 ssh -o BatchMode=yes -o ConnectTimeout=8 "$node" "bash -s -- homelab-storage-facts" <<< "$FACTS")"
  if [ "$(tail -n1 <<< "$out")" != end ]; then
    echo "ERROR $node: could not collect storage facts"; errors=1; continue
  fi
  while read -r kind name rest; do
    case "$kind" in
      storage) [ "$rest" = active ] && echo "OK    $node storage $name active" \
                 || { echo "FAIL  $node storage $name is $rest"; findings=1; } ;;
      rootfs)  [ "$rest" = clean ] && echo "OK    $node CT $name rootfs clean" \
                 || { echo "FAIL  $node CT $name rootfs: $rest"; findings=1; } ;;
      kernel)  echo "FAIL  $node kernel: $name $rest"; findings=1 ;;
      error)   echo "ERROR $node: $name $rest"; errors=1 ;;
    esac
  done <<< "$out"
done

(( errors )) && exit 2
exit "$findings"
