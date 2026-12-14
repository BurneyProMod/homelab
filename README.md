# Homelab

Infrastructure as code for a three-node Proxmox cluster, a bare-metal media and
management host (`burndev`), a Synology NAS, k3s and a Raspberry Pi monitoring
stack. The repository is the source of truth: what runs live is described
here, deployed from here, and checked against here every night.

## Layout

| Path | What it holds |
|------|---------------|
| `inventory/` | **Start here.** Hosts, guests, services, network, storage. `hosts.yml` drives Ansible, stack deploys and the backup manifest. |
| `iac/docker/<host>/<stack>/` | Every Compose stack, exactly as deployed. `_shared/` holds stacks used on many hosts (autoheal). |
| `iac/ansible/` | Playbooks and roles: stack deploys, Proxmox updates, vzdump, restart policies, guest autostart. |
| `iac/kubernetes/` | k3s app manifests. |
| `iac/hosts/` | Host files not managed by a stack (systemd units on burndev). |
| `iac/backup/` | Cron files for burndev. |
| `config/caddy/` | Edge Caddy + keepalived pair (deployed by `scripts/deploy-caddy.sh`). |
| `config/hosts.yaml` | **Generated** backup runner manifest (`make render`). Do not edit. |
| `scripts/` | Backup runner, drift checks, audit collectors, health check. |
| `docs/` | Architecture, runbook, how-to, audits, incidents. |

## Everyday commands

```bash
make validate                        # lint, policy, inventory, render check, k8s parse
make audit                           # read-only live collection + drift report
make stacks-check                    # does any Compose stack differ from the repo?
make deploy-stacks HOST=lxc-114      # deploy one host's stacks (STACK=a,b to narrow)
make render                          # regenerate config/hosts.yaml after inventory edits
make backup-check                    # vzdump freshness
```

Adding a host, guest, stack or k8s app: see [docs/howto-add.md](docs/howto-add.md).
Tools, exit codes, side effects, ownership and rollback: [docs/operator-reference.md](docs/operator-reference.md).

## How it stays correct and healthy

- **One source of truth.** `inventory/hosts.yml` lists every host and guest with
  its role, Compose stacks and backup sources. The Ansible inventory, stack
  deployer and backup manifest all read it.
- **Policy checked on every PR.** `make validate` enforces restart policies,
  healthchecks, k8s probes and backup fields on every stack and guest
  (`scripts/check-policy.py`, exceptions with reasons in `iac/docker/policy.yml`).
  GitHub Actions (`.github/workflows/validate.yml`) and `make validate-container`
  on burndev run it in the same pinned image (`tests/Dockerfile`), offline.
- **Self-healing (restart, never reconfigure).** Docker restart policies,
  autoheal (restarts unhealthy containers), systemd `Restart=on-failure` for
  the edge pair, k8s liveness/readiness probes, and a Proxmox timer that starts
  `onboot` guests left stopped after a node boot.
- **Nightly detection.** `scripts/homelab-health-check.sh` (05:30 on burndev)
  runs every drift and freshness check and exports `homelab_check_success`
  metrics. Grafana rules in the `homelab-health` group show failures. No
  notification route is configured yet, so state is visible in Grafana only.

## Secrets

Never committed. Stack `.env` files live in `~/.secrets/docker-<stack>.env` on
burndev. Values for templated config files (`*.j2`) live in
`~/.secrets/docker-<stack>.tmpl.env`. Runner and cluster secrets stay in
`secrets/homelab.env`. Each stack lists its keys (names only) in `.env.example`
or, for template values, `tmpl.env.example`; `make validate` checks both.
