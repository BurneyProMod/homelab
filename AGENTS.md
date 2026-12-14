# AGENTS.md

Operating context for coding agents working in this repository.

## Repo facts

- Branch: `refactor` (not yet merged to `main`; do not push without the owner).
- Remote: `git@github.com:BurneyProMod/homelab.git`.
- Authoritative working tree and secrets host: `burndev ~/dev/homelab`.
- Root jobs on burndev run from `/opt/homelab/current`, a root-owned release
  installed by `scripts/deploy-burndev-jobs.sh --apply`, never from the checkout.
- Secrets are never committed: `secrets/homelab.env`, `~/.secrets/docker-*.env`,
  `~/.secrets/docker-*.tmpl.env`, `iac/kubernetes/secrets.yaml`.

## Sources of truth

| Layer | Source |
|-------|--------|
| Hosts, guests, roles, stacks, backup sources | `inventory/hosts.yml` |
| Services, network, storage (facts) | `inventory/{services,network,storage}.yml` |
| Backup runner settings | `inventory/backup.yml` (read by `scripts/backup_plan.py`) |
| Compose stacks | `iac/docker/<host>/<stack>/` (+ `_shared/`) |
| k3s apps | `iac/kubernetes/` |
| Edge Caddy pair | `config/caddy/` |
| Policy exceptions | `iac/docker/policy.yml` |

Live state wins when it disagrees with the repo: record it, do not hide drift.
`make audit` shows the differences.

## Rules

- Run `make validate` after any change; it must pass before a deploy.
- Backup targets come from the inventory through `scripts/backup_plan.py`;
  there is no generated copy to keep in step.
- Live changes go through the repo (`make deploy-stacks`, deploy scripts,
  playbooks with `--check --diff` first), never by hand on a host.
- Grafana notifications stay off until the owner picks a destination.
- `audit/` is gitignored raw evidence (IPs, host details); do not commit it.
- `docker/` at the repo root holds only untracked legacy runtime data; leave it.
