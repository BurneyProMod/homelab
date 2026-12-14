# Terraform / OpenTofu

Proxmox infrastructure definitions.

## Future contents

- `providers.tf` — Proxmox provider configuration.
- `variables.tf` — tunable values (IPs, storage names, etc.).
- `main.tf` — cluster settings, bridges, storages.
- `guests/` — one file per LXC/VM (Caddy, Authentik, apps, k3s nodes).

## Notes

- Guest IDs must match the inventory in `inventory/hosts.yml`.
- NFS-backed root disks are a known anti-pattern in the current design; IaC
  should move them to local-lvm/ZFS once a storage decision is made.
- Keepalived VIP and Caddy pair should be defined together.
