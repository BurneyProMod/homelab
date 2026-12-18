# Scripts

Bash scripts use `set -euo pipefail` (or `-uo` where a check must continue)
and pass `shellcheck` (`make lint`). Checks exit 0 clean, 1 drift, 2 could
not check; see [docs/operator-reference.md](../docs/operator-reference.md).

| Script | Purpose |
|--------|---------|
| `homelab-health-check.sh` | Nightly: all drift/freshness checks → Prometheus metrics |
| `audit/collect.sh`, `audit/probe-*.sh`, `audit/compare.py` | Read-only live collection and drift report (`make audit`) |
| `check-policy.py` | Stack, edge, monitoring, k3s and backup policy (`make policy`); rules in `compose_policy.py`, `edge_policy.py`, `k8s_policy.py`, `monitoring_policy.py` |
| `backup_plan.py` | The backup plan from `inventory/` as tab-separated lines for the backup, restore and runner scripts (`make inventory-lint`) |
| `validate-inventory.py`, `check-ansible-inventory.py` | Inventory parse + semantic rules (`inventory_policy.py`) and Ansible inventory checks |
| `list-shell-scripts.sh` | Every shell script in the repo, for `make lint` |
| `health_policy.py` | Which failed systemd units `make audit` reports |
| `backup-app-data.sh` | Nightly app-data backup (runs on LXC 115 from `/opt/homelab/current`) |
| `backup_snapshot.py` | Publish the staged recovery point, keep seven daily and four weekly copies, write `backup-status.json` |
| `check-app-data-freshness.py` | `make app-backup-check` reads the latest status and snapshot on the NAS |
| `deploy-backup-runner.sh`, `check-backup-runner-drift.sh` | Ship / check the runner on LXC 115 |
| `k3s_maintenance.py` | Quiesce/restore k3s workloads for a backup; the cluster maintenance lease (used by `backup-app-data.sh`, `deploy-k8s.sh`) |
| `deploy-burndev-jobs.sh`, `lib/release.sh` | Install burndev's root jobs (and the runner's code) as root-owned releases |
| `backup-burndev-config.sh` | burndev config backup (root cron) |
| `backup-secrets.sh` | Encrypted copy of burndev's secrets (called by the config backup) |
| `backup-metrics.sh` | Backup freshness → node-exporter textfile (root cron, 5 min) |
| `check-backup-freshness.py` | vzdump freshness (`make backup-check`) |
| `check-storage.sh` | Proxmox storages active, container rootfs ext4 clean, no kernel ext4 errors (nightly `storage` check) |
| `deploy-caddy.sh`, `check-caddy-drift.sh` | Edge Caddy pair |
| `deploy-k8s.sh`, `check-k8s-drift.sh` | k3s manifests |
| `sync-synology.sh` | Mirror the repo to the NAS |
| `lib-*.sh`, `lib/*.sh` | Shared helpers: `lib/caddy-pair.sh` (pair facts from the inventory), `lib/caddy-node.sh`, `lib/cronlog.sh` |
