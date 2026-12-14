# Scripts

Bash scripts use `set -euo pipefail` (or `-uo` where a check must continue)
and pass `shellcheck` (`make lint`).

| Script | Purpose |
|--------|---------|
| `homelab-health-check.sh` | Nightly: all drift/freshness checks → Prometheus metrics |
| `audit/collect.sh`, `audit/probe-*.sh`, `audit/compare.py` | Read-only live collection and drift report (`make audit`) |
| `check-policy.py` | Restart/healthcheck/probe/backup policy (`make policy`) |
| `render-backup-config.py` | Generate `config/hosts.yaml` from the inventory (`make render`) |
| `validate-inventory.py`, `check-ansible-inventory.py` | Inventory YAML and Ansible inventory checks |
| `backup-app-data.sh` | Nightly app-data backup (runs on LXC 115 from `/opt/homelab`) |
| `deploy-backup-runner.sh`, `check-backup-runner-drift.sh` | Ship / check the runner on LXC 115 |
| `backup-burndev-config.sh` | burndev config backup (root cron) |
| `backup-metrics.sh` | Backup freshness → node-exporter textfile (root cron, 5 min) |
| `check-backup-freshness.py` | vzdump freshness (`make backup-check`) |
| `deploy-caddy.sh`, `check-caddy-drift.sh` | Edge Caddy pair |
| `deploy-k8s.sh`, `check-k8s-drift.sh` | k3s manifests |
| `deploy-servarr.sh`, `check-servarr-drift.sh` | Legacy wrappers; `make deploy-stacks HOST=burndev STACK=servarr` does the same |
| `sync-synology.sh` | Mirror the repo to the NAS |
| `lib-*.sh` | Shared helpers for the backup scripts |
