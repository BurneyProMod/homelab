# Inventory

Machine-readable inventory of the homelab as it exists today.

Files are YAML and are validated by `make inventory-lint`.

| File | Contents |
|------|----------|
| `hosts.yml` | Physical hosts, Proxmox guests, Pis, appliances |
| `services.yml` | Services, where they run, endpoints, state, data class |
| `network.yml` | Subnets, IPs, DNS, bridges, VIP |
| `storage.yml` | Disks, pools, mounts, exports, backups |
| `backup.yml` | Backup runner settings (read with `hosts.yml` by `scripts/backup_plan.py`) |

`hosts.yml` is also the machine source: each guest/host carries `role`,
`stacks` (Compose stacks deployed there) and `backup` (`null` = vzdump only).
`vzdump: false` marks a retired guest that is in no vzdump job on purpose.

## Verification status

- `verified: <date>` — last confirmed against live state (latest full audit:
  2026-12-12; re-check any time with `make audit`).
- `assumed` — inferred from names/docs, not checked.
