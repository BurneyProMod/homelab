# Migration plan: current state → Infrastructure as Code

## Principles

- No big-bang rewrites. Each step is reviewable and reversible.
- Live state wins during migration; update inventory first, then IaC.
- Keep the untracked reference evidence (`audit/`, `ansible/`, `docker/jellyfin/`,
  `docker/servarr/`) intact until the new IaC is proven.

## Phase 0 — Stabilize (do not IaC yet)

These are prerequisites from `audit/2026-10-10/verification/roadmap-corrected.md`.

| ID | Task | Why |
|----|------|-----|
| P0-1 | Find the sixth burndev data disk | Prevent 1.5 TiB loss |
| P0-2 | Fix vzdump job selection | Get restorable guest images |
| P0-3 | Repair app-data backup | Protect DBs and volumes nightly |
| P0-5 | Copy Trilium backup off-device | Most exposed irreplaceable dataset |
| P0-6 | Snapshot Immich and copy off-site | Largest photo-loss exposure |
| P0-7 | Fix burndev mergerfs mount ordering | Restore media stack |
| P0-8 | Add alerting | Replace silent failures |
| P0-9 | Push repository | Stop drift between repo and remote |
| P0-10 | Close LAN-wide secrets exposure | Security |

## Phase 1 — Adopt low-risk configs into IaC

| Step | Target | Approach |
|------|--------|----------|
| 1.1 | Caddy edge config | Move `config/caddy/Caddyfile` into `iac/docker/caddy/` or `iac/terraform/` |
| 1.2 | k3s stateless apps | Rewrite `kubernetes/apps/` manifests under `iac/kubernetes/` |
| 1.3 | Docker Compose apps | Rewrite one LXC stack at a time under `iac/docker/` |
| 1.4 | Monitoring | Adopt kwsdisplay Compose into `iac/docker/monitoring/` |

## Phase 2 — Guest definitions

| Step | Target | Approach |
|------|--------|----------|
| 2.1 | Proxmox bridges, storages | Terraform/OpenTofu `iac/terraform/` |
| 2.2 | LXC definitions | One `proxmox_lxc` resource per guest |
| 2.3 | k3s VMs | Terraform VM resources |

## Phase 3 — Data and storage

| Step | Target | Approach |
|------|--------|----------|
| 3.1 | Move NFS-rooted LXCs to local storage | `pct move-volume` + Terraform update |
| 3.2 | Adopt burndev mergerfs fstab | Ansible role |
| 3.3 | Adopt Synology exports | Document in `inventory/storage.yml`; automate via DSM API if possible |

## Phase 4 — Infrastructure as Code

| Step | Target | Status |
|------|--------|--------|
| 4.1 | Servarr compose | tracked in `docker/servarr/`; deploy/drift scripts |
| 4.2 | Caddy HA pair | tracked in `config/caddy/`; deploy/drift scripts |
| 4.3 | Backup runner local code | deployed to `/opt/homelab` on LXC 115; deploy/drift scripts |
| 4.4 | k3s app manifests | tracked in `iac/kubernetes/`; deploy/drift scripts |

Alerting was implemented in Phase 3D. GitHub push remains a separate publishing
step; the NAS mirror is maintained by `scripts/sync-synology.sh`. See
`docs/architecture.md` for the current deploy and drift commands.

## Done criteria

- `inventory/` matches live state within 24 hours of any change.
- All desired state lives in `iac/` or `scripts/`.
- `make validate` passes before every deploy.
- No manual edits on hosts except secrets and one-off debugging.
