# Incident: CT 113 (`archives`) rootfs corruption after double power loss, 2026-11-11

Status: resolved 2026-12-11 (see "Repair").

## Summary

On 2026-11-11, all three Proxmox nodes went down uncleanly **twice**:

| Node     | Boot ended (unclean) | Next boot ended (unclean) | Current boot |
|----------|----------------------|---------------------------|--------------|
| pve-core | 13:48                | 14:02:54                  | 14:22        |
| pve-exu  | 13:53                | 14:02:36                  | 14:21:53     |
| pve-gpu  | 13:48                | 14:03:02                  | 14:22        |

None of the journals show a shutdown sequence, so this was almost certainly a site power event and not something the cluster did (no HA fencing log, every node affected). The second outage hit about 2 minutes after the nodes came back up, while the HA containers were starting. CT 113's rootfs is a raw ext4 image on NFS (`synology-ha:113/vm-113-disk-0.raw`, loop-mounted on pve-exu). At that moment the CT was writing its boot-time files: Proxmox rewrites `/etc/hosts` and `/etc/network/interfaces` on every start, and Docker rewrites each container's `config.v2.json`. The power cut stopped those blocks from reaching the NAS. The CT's ext4 journal then replayed metadata that pointed at data blocks that were never written (zeros and garbage).

At the third boot (14:25:39), the kernel reported `EXT4-fs error (device loop1): ext4_validate_block_bitmap: bg 244: bad block bitmap checksum`. The superblock has said `clean with errors` ever since. The fs was mounted with `errors=continue`, so the CT kept running without anyone noticing.

## Symptoms (since 2026-11-11 14:25, unnoticed for 30 days)

- `/etc/network/interfaces` contains 67 NUL bytes plus garbage between the `lo` and `eth0` stanzas. ifupdown can't parse it, so `eth0` stays DOWN and 192.168.1.63 is unreachable.
- `/etc/hosts` contains NUL bytes.
- All 4 `/var/lib/docker/containers/*/config.v2.json` are corrupt (`invalid character '\x00'`), so `docker.service` loops in `activating`.
- Nightly vzdump of 113 kept failing (failure mail went unnoticed; the tmpdir bug on `synology-ha` was a separate failure that hid this one).

## Scope and data at risk

- **Karakeep data: none lost.** In the CT, `karakeep_data/_data/db.db` passes `PRAGMA integrity_check` (24 bookmarks, newest ~2026-08-03). It is byte-identical (sha256) to the NAS app-data copy at `backups/homelab/current/docker/archives/volumes/karakeep_data/db.db`. Both hold 124 asset files. Meilisearch is only a derived index and can be rebuilt.
- Package files: `dpkg --verify` is clean (only the expected PVE-modified `container-getty@.service`).
- **Other CTs on `synology-ha`** (110, 111, 112, 115, 119, 124): superblocks `clean`, no NUL bytes in recently modified `/etc` files, no unparseable Docker container JSON. Only 113 was hit.
- vzdump archives exclude `/var/lib/docker` and `/home/npburney`, so they contain neither karakeep's volumes nor its compose dir. The app-data backup on the NAS is the only copy of those. The pre-incident archives `vzdump-lxc-113-2026_08_07-10_37_17` and `vzdump-lxc-113-2026_10_23-02_04_20` on `syn-backups-exu` are marked **protected**.

## Repair

Plan approved 2026-12-11 (fsck in place). Done 2026-12-11; CT 113 is back on the network and karakeep is running.

1. Stopped CT 113 (`pct shutdown 113 --forceStop 1`).
2. Made a sparse safety copy of the disk, verified with `cmp`:
   `/mnt/synology/homelab/backups/hosts/proxmox/pve-exu/ct113-pre-fsck-20261211/` (`vm-113-disk-0.raw` + `113.conf`).
3. A read-only `e2fsck -fn` showed damage only to the free-space accounting in block group 244 (block bitmap differences, bad bitmap checksum, wrong free-block counts). There were no inode, directory or link-count errors.
4. The user ran `pct fsck 113 --force` by hand. A second `e2fsck -fn` came back clean, and the superblock now reads `clean`.
5. With the CT stopped, used `pct mount 113` to rewrite `/etc/network/interfaces` and `/etc/hosts`. The corrupt originals are kept in `/root/corrupt-files-20261211/` inside the CT. Then `pct start 113`: eth0 is up and 192.168.1.63 answers ping.
6. Docker had three separate corrupt stores. Each was moved aside, not deleted:
   - `/var/lib/docker/containers/*` (4 container configs) → `/root/docker-corrupt-containers-20261211/`
   - `/var/lib/containerd` (bbolt `meta.db` panic: "multiple references") → `/root/containerd-corrupt-20261211/`. Docker uses the containerd image store, so every image had to be re-pulled.
   - `/var/lib/docker/network/files/local-kv.db` (bbolt "circular dependency" panic in libnetwork) → `/root/docker-local-kv.db.corrupt-20261211`
7. `gcr.io/zenika-hub/alpine-chrome:124` can no longer be pulled: the registry project has billing disabled. Switched the compose file to the same image on Docker Hub, `zenika/alpine-chrome:124`; the original is kept as `docker-compose.yml.bak-20261211`.
8. `docker compose up -d --build`. All 4 containers are up, `/api/health` returns ok, and `db.db` still holds 24 bookmarks. `docker` and `containerd` are enabled.

Cleanup once you are happy with it: delete the NAS safety copy (~11 GB) and the `/root/*-20261211` folders inside the CT.

## Lessons / follow-ups

- Raw ext4 images on NFS are not crash-safe if the NAS or the clients lose power mid-write. A UPS with NUT-triggered clean shutdown for the nodes and the Synology is the real fix.
- Run with `errors=remount-ro` (or alert on the `EXT4-fs error` kernel message / `Filesystem state: clean with errors`), so corruption surfaces on day 1 and not day 30.
- Alert on a CT that is `running` but unreachable (ping or blackbox probe of 192.168.1.63).
- After any unclean cluster-wide outage, run `dumpe2fs -h /dev/loopN | grep state` for every `synology-ha` CT.
