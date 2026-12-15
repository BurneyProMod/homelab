
---

## 6. Phase 3A — burndev storage and backup verification (2026-10-22)

### 6.1 disk6 status

**Confirmed failure.**

- Only five data disks are enumerated by the kernel (`sda`, `sdb`, `sdd`, `sde`, `sdf`)
  plus the boot SSD (`sdc`). There is no `sdg` or additional SCSI target.
- `lsscsi` shows five disks on HBA target IDs 0:0:0:0 through 0:0:4:0 and the SSD
  on a separate controller. The HBA (Broadcom/LSI SAS3008) has eight ports, but
  only five are populated/detected.
- `/dev/disk/by-label/` contains `disk1` through `disk5` only; `disk6` has no
  label symlink.
- `/data/disks/disk6` is an empty directory owned by `root:root`, not a mounted
  filesystem.
- Kernel logs show `Expecting device dev-disk-by\x2dlabel-disk6.device` but no
  subsequent timeout or error; the device simply never appears.
- No SMART data could be read without root access.

**Conclusion:** the sixth physical disk is not connected to the running system.
It may be disconnected, failed, or intentionally removed. The pool is operating
with five of six configured branches.

### 6.2 Mergerfs and mount dependencies

**Verified.**

- Live mergerfs mount: `1:2:3:4:5:6 on /data/pool type fuse.mergerfs ...`
- Extended attributes on `/data/pool/.mergerfs` show the configured branches as
  `/data/disks/disk1=RW` through `/data/disks/disk6=RW`, confirming disk6 is still
  in the configured set.
- `branches-mount-timeout` is `0`, so mergerfs does not wait for missing
  branches.
- `systemctl list-dependencies data-pool.mount` shows no dependency on the
  individual disk mounts; the pool can mount before or without the data disks.
- `/etc/fstab` contains active entries for `LABEL=disk1` through `LABEL=disk6`
  and the mergerfs line referencing all six branches. It also contains
  commented legacy lines.

**Risk:** a missing disk is silently ignored. Writes could land on the remaining
branches, and if disk6 later reappears with old data, the pool would see two
versions of the same paths.

### 6.3 NFS export configuration

**Verified.** `/etc/exports` on burndev contains:

```
/data/pool/burntv 192.168.1.0/255.255.255.0(rw,fsid=0,no_root_squash,no_subtree_check)
```

- Scope: entire 192.168.1.0/24 LAN.
- `no_root_squash` grants remote root full access.
- `nfsd` is listening on TCP/UDP 2049.
- `exportfs -v` could not be run without root.

### 6.4 App-data backup integrity

**Confirmed failure.**

- PyYAML (`python3-yaml`) is not installed in LXC 115.
- `lib-config.sh` falls back to a grep parser for `guests` and `nodes`, but
  `cfg_guests_backup` and `cfg_pg_targets` have no grep fallback.
- Every run logs the two errors above, then measures the existing backup
  directory and logs "complete".
- All backup subdirectories on the NAS were last modified on 2026-08-13 or
  2026-08-14; no current guest data is being copied.
- Postgres dumps in `backups/homelab/postgres/` are also from 2026-08-11 through
  2026-08-13.
- Actual backup size is 17G as measured from LXC 115; from Synology's
  unprivileged `npburney` account most directories are unreadable and only
  ~5.7G is visible.

**Backup scope in the stale set**

| Category | Last modified | Status |
|----------|---------------|--------|
| docker/* | 2026-08-13 | Stale |
| native/caddy-* | 2026-08-13 | Stale |
| native/jellyfin | 2026-08-13 | Stale |
| native/sonarr, radarr, lidarr, prowlarr | 2026-08-13 | Stale; these LXCs no longer exist |
| k8s/* | 2026-08-10 to 2026-08-12 | Stale |
| postgres/* | 2026-08-11 to 2026-08-13 | Stale |

**Data at risk:** everything changed since 2026-08-13, including Immich photos,
Paperless documents, Actual Budget records, Trilium notes, k3s PVCs, and the
newly migrated media stack on burndev.

### 6.5 Other backups

| Mechanism | State | Verified |
|-----------|-------|----------|
| burndev host config | Runs daily 01:00; log shows activity | yes |
| kwsdisplay host config | Runs daily 01:30; log shows activity | yes |
| Grafana config | Runs daily 01:45; log shows activity | yes |
| Home Assistant pull | Runs daily 02:15; pulls small addon backups | yes |
| vzdump | Jobs defined but select no guests | yes |
| etcd snapshots | Local on k3s-core only | yes |
| Repo mirror | Commented out in crontab | yes |

No restore test has been performed for any backup set.

---

## 7. Storage and backup assessment

### Verified healthy components

- Five data disks are mounted and writable.
- mergerfs pool `/data/pool` is mounted and serving data.
- NFS export is active.
- Media stack on burndev is running and accessible.

### Confirmed failures

- `disk6` is physically absent from the running system.
- App-data backup is **not copying any guest data** since 2026-08-13/14 despite
  daily "complete" log messages.
- `vzdump` jobs select no guests.
- PyYAML missing in LXC 115.

### Unverified conditions

- Physical reason for missing `disk6`.
- Whether any data from `disk6` is missing from the pool.
- SMART health of existing disks (requires root).
- Whether the NAS mirror copy of `secrets/homelab.env` is still mode 775.

### Data-loss risks

| Risk | Severity | Notes |
|------|----------|-------|
| No current app-data backups | **Critical** | All services unprotected since 2026-08-13 |
| Missing disk6 | **High** | 1.52 TiB was on this disk per Oct 10 audit; pool may have holes |
| No restore test | **High** | Even stale backups are untrusted |
| No off-site copy | **High** | Single-site protection only |
| Stale backup config drives NAS mirror | **Medium** | `config/hosts.yaml` on NAS still references retired LXCs |

### Recommended corrective actions

| Priority | Action | Verification | Rollback |
|----------|--------|--------------|----------|
| P0 | Install `python3-yaml` in LXC 115 | `python3 -c "import yaml"` succeeds | `apt remove python3-yaml` |
| P0 | Run one app-data backup manually and inspect logs for actual rsync/pg_dump activity | New files in backup dir with today's mtime | N/A (just a test) |
| P0 | Update `config/hosts.yaml` on the NAS mirror to match current inventory (remove retired LXCs, add burndev media stack) | Dry-run lists correct guests | Restore previous hosts.yaml from NAS snapshot or git |
| P1 | Resolve `disk6`: power off, reseat cables, check BIOS/HBA, or declare it removed and update `fstab`/mergerfs branch list | Disk appears in `lsblk` and mounts, OR clean config without disk6 | Restore saved fstab; do not run fsck repair without copy |
| P1 | Add mount dependencies so mergerfs waits for disk mounts | `systemctl list-dependencies data-pool.mount` shows disk mounts | Remove dependencies |
| P1 | Perform a restore test of one non-critical app to a scratch location | App starts from restored copy | Destroy scratch copy |
| P2 | Move backup script authority from NAS mirror to local repo + inventory | Cron runs local script | Revert cron entry |
| P2 | Establish backup alerting on `last-success` age | Stop a test container, alert fires | Remove alert rule |

---

## 8. Phase 3B — Backup coverage restored (2026-10-22)

### Actions taken

1. **Protected current data.** Manual emergency copies of irreplaceable data
   were created under `/mnt/synology/homelab/backups/homelab/emergency-2026-10-22/`
   before modifying the runner:
   - Postgres dumps: Immich (207M), Authentik (63M), Paperless (2.8M).
   - File rsyncs: Immich library (1.5G), Actual Budget, Paperless config.

2. **Repaired the backup runner in LXC 115.**
   - Installed `python3-yaml`.
   - Added `burndev` host key to LXC 115 `known_hosts` and authorized the
     backup-runner key for `npburney@burndev`.
   - Reconciled `config/hosts.yaml` with live inventory:
     - Removed retired Proxmox media LXCs 201–205.
     - Disabled backup for stopped LXCs 114 and 123.
     - Removed non-existent Rackpeek and stopped Scanopy sources.
     - Removed `operations` from `pg_targets` (no postgres container).
     - Added `burndev-media` standalone entry for the migrated Servarr/Jellyfin
       configs.
   - Updated `backup-app-data.sh`:
     - Added standalone-host support (burndev-media) without stopping containers.
     - Added an abort if no backup targets are discovered.
     - Fixed the k3s scale-back loop by adding `ssh -n` so the replica list is
       not consumed by `ssh` reading stdin.
     - Improved completion logging to report target counts and failures.
   - Updated `lib-config.sh` to expose `cfg_standalone_backup`.
   - Updated `lib-paths.sh` to use `backups/homelab/current` as the backup root,
     avoiding NFS ownership conflicts with legacy directories.

3. **Executed supervised backups.** Three runs were performed:
   - First run exposed legacy-directory permission failures and the k3s
     scale-back bug; 37 warnings, exit 1.
   - Second run after moving to `.../current` succeeded with 6 warnings
     (missing rackpeek/scanopy paths), exit 1.
   - Third run after cleaning hosts.yaml succeeded with **0 failures**, exit 0.

4. **Verified backup artifacts.**
   - 9 Proxmox guests, 1 standalone host, 3 postgres targets, 3 k3s nodes.
   - Postgres dumps are valid PostgreSQL dumps.
   - 34 `.owners` manifests captured.
   - k8s PVCs copied (2.4G on k3s-core).
   - burndev media configs and databases copied.

5. **Performed isolated restore tests.**
   - Restored `tasks.md` backup to `/tmp/restore-test-tasks-md` on LXC 115;
     files and `.owners` manifest intact.
   - Verified Paperless postgres dump contains 74 tables and 74 COPY data
     sections.

### Remaining issues

- `restore-app-data.sh` still has a HARD DISABLE guard from 2026-08-13. A
  real end-to-end restore to a live guest has not been performed.
- Legacy backup directories under `/volume1/homelab/backups/homelab/` retain
  mixed ownership and are read-only for the runner. They are preserved but not
  updated.
- Burndev media configs are copied while containers run (no quiesce). This is
  acceptable for config/SQLite recovery but documented as crash-consistent.
- Proxmox `vzdump` jobs still select no guests.
- No backup alerting is in place.

### Service impact during supervised backup

The following services were briefly stopped for consistent snapshots:
- LXC 110: LLDAP, OpenBao
- LXC 112: Vikunja, Actual Budget, tasks.md
- LXC 113: Karakeep
- LXC 119: Paperless
- LXC 124: Scrutiny

The following k8s workloads were scaled to 0 during PVC copy and restored:
- default: changedetection, changedetection-browser, homarr, homebox, manyfold,
  manyfold-redis
- tools: code-server, kanboard, omni-tools, trilium

Immich, burndev media stack, and Caddy LXCs were not stopped.

## 9. Phase 3C — Proxmox backup coverage restored (2026-10-22)

### Inspection findings

- Three `vzdump` jobs were defined in `/etc/pve/jobs.cfg` for pve-core, pve-exu,
  and pve-gpu at 02:00 daily, targetting `syn-backups-*` storage on the NAS.
- The scheduler (`pvescheduler`) was active but logged the same error every
  night:
  ```
  400 Parameter verification failed.
  vmid: property is missing
  ```
- The jobs specified `node` and `storage` but no `vmid`. Proxmox requires an
  explicit guest list for scheduled vzdump jobs.
- Existing archives were present but stale; the most recent were manual backups
  of retired LXCs 201–205 and lxc-100 taken before destruction on 2026-10-17.
- NAS free space: 40T, so guest disk sizes (max 124G LXC root, 31G VM disks)
  are not a constraint.
- Schedule does not conflict with app-data backup (02:00 vs 04:00).

### Configuration changes applied

Updated `/etc/pve/jobs.cfg` (cluster-wide, backed up to
`/etc/pve/jobs.cfg.bak.20261022`):

| Job | Node | VMIDs added | Retention change |
|-----|------|-------------|------------------|
| backup-daily-core | pve-core | 103,104,110,114,115,118,120 | keep-last=2 → keep-last=10 |
| backup-daily-exu | pve-exu | 102,112,113,119,123,124,121 | keep-last=2 → keep-last=10 |
| backup-daily-gpu | pve-gpu | 101,111,122 | keep-last=2 → keep-last=10 |

Retention was increased temporarily so existing archives are not pruned until
fresh backups are verified. `pvescheduler` was restarted and now starts without
errors.

### Backup and restore test

- **Source:** LXC 104 `homelable` (running, replaceable, DHCP).
- **Command:** `vzdump 104 --storage syn-backups-core --mode snapshot --compress zstd`
- **Result:** success, 30s runtime, 1.7GiB written, 448MB archive.
- **Archive verified:** `tar.zst` readable; contains `etc/vzdump/pct.conf`,
  rootfs tree, and application data.
- **Restore test:** `pct restore 999 <archive> --storage local-lvm --start 0`
  succeeded. Restored CT 999 was mounted, hostname and rootfs contents verified.
- **Cleanup:** `pct destroy 999` removed config and disk.

### Exclusions

The following guests are not included in any vzdump job:

| VMID | Name | Reason |
|------|------|--------|
| 100 | jellyfin | Retired; destroyed 2026-10-17 |
| 116 | caddy (pve-exu) | Disabled/retired in inventory |
| 117 | stepca | Disabled/retired in inventory |
| 201–205 | sonarr/radarr/lidarr/prowlarr/qbit | Retired media LXCs; destroyed 2026-10-17 |

### Remaining risks

- The scheduled jobs have not yet run end-to-end under the new config. The
  first scheduled run is tonight at 02:00.
- Retention is temporarily higher than desired (`keep-last=10`). After 2–3
  successful scheduled runs, reduce back to `keep-last=2` to match original
  policy.
- LXC 114 (files) and 123 (stash) are stopped and fail to start, but their
  root disks are still on shared storage and are now backed up.

## 10. Phase 3D — Backup monitoring and alerting (2026-10-22)

### Design decisions

- Used the existing kwsdisplay monitoring stack (Prometheus + Grafana) instead
  of adding Alertmanager or Pushgateway.
- Exposed backup metrics via the burndev node-exporter textfile collector;
  burndev already mounts the NAS backup tree at `/mnt/syn/backups/`.
- Routed notifications through a Grafana webhook contact point to a Home
  Assistant automation (`homelab_backup_alert`) that sends to `notify.home_phones`.

### Implementation

- `scripts/backup-app-data.sh` now writes
  `$NAS_ROOT/backups/homelab/backup-status.json` when it finishes, recording
  success/failure, timestamps, and target counts.
- `scripts/backup-metrics.sh` runs every 5 minutes on burndev (root cron) and
  writes `/var/lib/node-exporter/textfile_collector/homelab_backup.prom`. It
  checks:
  - app-data status JSON
  - Proxmox vzdump archives per node (expected VMIDs from `inventory/hosts.yml`)
  - burndev host config backup tree
  - kwsdisplay config backup tree
  - Grafana DB backup file
  - Home Assistant backup tree (when present)
  - NAS backup storage free space
- burndev node-exporter was reconfigured with
  `--collector.textfile.directory=/var/lib/node-exporter/textfile_collector`.
- Grafana provisioning added to the repo under `iac/monitoring/grafana/`:
  - `alert_rules.yml` — 10 backup alert rules
  - `contact_points.yml` — Home Assistant webhook
  - `notification_policies.yml` — default route to HA webhook
- Provisioning files were copied to
  `/opt/docker/monitoring/grafana/provisioning/alerting/` and Grafana was
  restarted.

### Alert rules

| Alert | Condition |
|-------|-----------|
| App-data backup failed | `homelab_backup_success{job="app-data"} == 0` |
| App-data backup stale | `collector_last_run - last_success{job="app-data"} > 28h` |
| App-data backup incomplete | `completed_targets{job="app-data"} < expected_targets{job="app-data"}` |
| Proxmox vzdump failed | `homelab_backup_success{job=~"vzdump-.*"} == 0` |
| Proxmox vzdump stale | `collector_last_run - last_success{job=~"vzdump-.*"} > 28h` |
| Proxmox vzdump incomplete | `completed_guests{job=~"vzdump-.*"} < expected_guests{job=~"vzdump-.*"}` |
| Config backup stale | `collector_last_run - last_success{job=~"burndev-config|kwsdisplay-config|grafana-db|homeassistant"} > 28h` |
| Backup storage low | `free / total < 0.1` |
| Collector not running | `time() - collector_last_run_seconds > 10m` |
| Textfile scrape error | `node_textfile_scrape_error == 1` |

### Validation

- Confirmed metrics appear at `http://192.168.1.50:9100/metrics` and are scraped
  by Prometheus on kwsdisplay.
- Confirmed Grafana loaded 11 alert rules (10 backup + existing Scrutiny rule).
- Synthetic failure test (`scripts/backup-metrics-test.sh`) caused multiple
  backup alerts to fire and the webhook to reach Home Assistant.
- Home Assistant automation `homelab_backup_alert` triggered and sent a
  notification.

### Remaining risks

- The first real vzdump runs under the new job config are scheduled for tonight
  at 02:00. Until then, vzdump alerts will show incomplete/stale metrics.
- The next real app-data backup (which writes `backup-status.json`) is at 04:00.
  Until then, the app-data alert will show stale/missing metrics unless a status
  file is created manually.
- Recovery notification path was not fully verified because real backup metrics
  are not yet healthy; it will be exercised automatically after the scheduled
  backups succeed.
- `notify.home_phones` is used directly; if the household notification group
  changes, the HA automation must be updated.

## 11. Updated IaC adoption opportunities

1. **burndev storage layout** — resolve `disk6` and make `fstab` explicit before
   automating.
2. **Backup orchestration** — the app-data script is repaired but still runs
   from the NAS mirror. Rebuild it to read from `inventory/` and run from the
   local repo.
3. **Restore automation** — remove the HARD DISABLE guard in
   `restore-app-data.sh` after reviewing ownership and k3s restore paths.
4. **burndev media stack** — Jellyfin is in-repo; Servarr authority must be
   aligned.
5. **Caddy edge config** — low data risk.
6. **k3s manifests** — stable; ensure PVC restore path is tested.
7. **Backup alerting** — alert when app-data or vzdump `last-success` age
   exceeds threshold.
8. **Proxmox vzdump** — consider templating jobs from `inventory/hosts.yml`
   so guest lists stay in sync automatically.
