# Homelab

## Something broke

Run these from `~/dev/homelab` on **burndev**. Start with `make status`. It reads
the last 05:30 scan without connecting to any hosts. It lists failed checks,
log paths, unreachable Docker hosts and unhealthy container counts. If the
scan is missing or over 36 hours old, check `~/.local/state/homelab/health-check.log`.

| Symptom | Check now | Where to look |
|---|---|---|
| A host is down | `make ansible-ping HOST=lxc-114` | [Hosts and guests](inventory/hosts.yml) |
| A container or service is down | `make ansible-health HOST=lxc-114` | Failed units, unhealthy container names and root disk usage |
| Compose config looks wrong | `make stacks-check HOST=lxc-114` | [Stack files](iac/docker/) and the displayed diff |
| Public URL fails | `make check CHECK=caddy` | [Caddy routes](config/caddy/Caddyfile) and [network](inventory/network.yml) |
| k3s app fails | `make check CHECK=k8s` | [Workloads](iac/kubernetes/apps/) and [pod checks](docs/runbook.md#check-k3s-workloads) |
| App backup failed | `make app-backup-check` | Latest snapshot, stale targets and failure reasons. Add `VMID=114` for one guest. |
| Backups are late | `make check CHECK=backup-freshness` | Proxmox guest backups. Use `ha-backup` for Home Assistant or `backup-runner` for runner drift. |
| Unsure what changed | `make audit` | `audit/latest-drift.md` compares live state with the repo |

Replace `lxc-114` with an Ansible host or omit `HOST` for all eligible hosts.
Other check names are `stacks`, `inventory`, `syslog` and `validate`. A targeted check
refreshes its log and leaves the nightly metrics alone. Read the printed
`rc` as 0 for clean, 1 for a finding and 2 or higher for a check error.
A clean drift check only means the configuration matches.

## Make a change

- Find the [service](inventory/services.yml), [host](inventory/hosts.yml) or [storage](inventory/storage.yml). Follow [how to add infrastructure](docs/howto-add.md).
- Run `make validate` before deploying. [Operator reference](docs/operator-reference.md) covers dependencies, deployment, rollback and schedules.
- Use the [runbook](docs/runbook.md) for recovery, OpenBao, backups and updates.
  Secrets stay on burndev in `~/.secrets/`, `secrets/homelab.env` and
  `iac/kubernetes/secrets.yaml`. Never commit them.
- [Architecture](docs/architecture.md) explains the Proxmox cluster, k3s,
  Synology and monitoring. Grafana notifications are off.
