# iac/

Desired state, deployed from this repository.

| Directory | Contents | Deploy |
|-----------|----------|--------|
| `docker/` | Compose stacks per host, `_shared/` stacks, `policy.yml` | `make deploy-stacks HOST=..` |
| `ansible/` | Inventory (reads `inventory/hosts.yml`), playbooks, roles | see `ansible/README.md` |
| `kubernetes/` | k3s app manifests | `scripts/deploy-k8s.sh` |
| `hosts/` | Host files not owned by a stack (burndev systemd units) | by hand, as documented in each file |
| `backup/` | Cron files for burndev | `crontab` / `/etc/cron.d` |
| `homeassistant/` | Automation template (not installed) | by hand in HA |
| `terraform/` | Placeholder: Proxmox guests are not code-managed yet | — |
