# Architecture

## Summary

Three Lenovo mini PCs run a Proxmox VE 9.3 cluster running nine unprivileged
LXCs, three k3s VMs and one Docker VM (125). Five more LXCs (112, 113, 119,
123, 124) are stopped and kept for rollback; their stacks moved to VM 125. A separate bare-metal Debian box,
`burndev`, holds 68 TB of media on mergerfs and now also runs the entire media
stack (Jellyfin, *arr apps, qBittorrent) as Docker containers. A two-node Caddy
pair behind a keepalived VIP fronts all public sites, with Authentik + LLDAP for
SSO. Monitoring runs on a Raspberry Pi (`kwsdisplay`).

Last verified against live state: 2026-12-12 (`make audit` re-checks).

## Network flow

```
Internet → OPNsense (.1) → LAN 192.168.1.0/24
                                ↓
                        keepalived VIP .10
                                ↓
                    Caddy master (lxc-103) / backup (lxc-101)
                                ↓
            forward-auth → Authentik (.66) → LLDAP (.60)
                                ↓
            apps on VM 125 and LXCs, k3s NodePorts, burndev Docker services
```

## Execution stacks

| Service group | Stack | Layers |
|---------------|-------|--------|
| Edge | PVE → LXC → native Caddy + keepalived | 3 |
| SSO | PVE → LXC → Docker → local-lvm | 4 |
| Directory/secrets | PVE → LXC → Docker → loop image on NFS | 5 |
| Docker apps | PVE → VM 125 → Docker → local-lvm (stash library on NFS) | 4 |
| Files | PVE → LXC → Docker → loop image on NFS | 5 |
| Immich | PVE → LXC → Docker → NFS loop image + NFS library | 5+ |
| k3s apps | PVE → VM → k3s/containerd → local-path hostPath | 6 |
| Media stack | burndev bare metal → Docker → local mergerfs bind mounts | 2 |
| LLM | burndev bare metal → systemd/Docker | 2 |
| Monitoring | Pi → Docker → SD card | 2 |

## Deployment model

| Layer | Source in repo | Deployed by | Drift check |
|-------|----------------|-------------|-------------|
| Compose stacks (7 Docker hosts) | `iac/docker/<host>/<stack>/` | `make deploy-stacks` | `make stacks-check` |
| Edge Caddy + keepalived | `config/caddy/` | `scripts/deploy-caddy.sh` | `scripts/check-caddy-drift.sh` |
| k3s apps | `iac/kubernetes/` | `scripts/deploy-k8s.sh` | `scripts/check-k8s-drift.sh` |
| Backup runner (LXC 115) | `scripts/`, `inventory/hosts.yml` and `inventory/backup.yml` | `scripts/deploy-backup-runner.sh` | `scripts/check-backup-runner-drift.sh` |
| Proxmox node config | `iac/ansible/playbooks/proxmox-*.yml` | ansible-playbook | `--check --diff` |
| Guests, nodes, services (facts) | `inventory/` | n/a | `make audit` |

All of the drift checks run nightly through `scripts/homelab-health-check.sh`.
Proxmox guest definitions are not IaC-managed (no Terraform yet); the audit
compares them with `inventory/hosts.yml` instead.

## Open issues (as of 2026-12-12)

1. **No off-site copy, no NAS snapshots.** Everything backs up to the one
   Synology. Hyper Backup is not installed. Decision pending.
2. **OpenBao is sealed** (since the 2026-12-11 node reboots); it needs a
   manual unseal after every restart and its consumers are unknown.
3. **No alert notifications.** Grafana rules evaluate (`homelab-health`) or are
   paused (`homelab-backups`); no contact point exists until a destination is
   chosen.
4. **NFS-rooted LXCs.** 9 LXCs keep their root disk on the Synology, so the
   cluster depends on the NAS at runtime.
5. **Single resolver.** DNS/DHCP depends entirely on OPNsense, which the audit
   cannot inspect (no SSH).
6. **k3s storage.** Trilium and the other apps use node-pinned `local-path` PVs.
7. CTs 102 and 104 use DHCP addresses with no reservation recorded.

8. **Healthchecks.** autoheal restarts only unhealthy containers, so one
   without a healthcheck is not restarted when it hangs.

Earlier audit reports and issue lists are in git history.

## Design decisions to make

- Replace NFS root disks with local-lvm or ZFS.
- Introduce ingress to k3s or keep NodePorts.
- Adopt a secret manager (OpenBao exists but is sealed and its consumers are unknown),
  or keep `~/.secrets` on burndev.
- Off-site backup target (Hyper Backup to cloud, or a second site).
- Alert destination (Home Assistant webhook, ntfy, email with SMTP).
- Proxmox guests as code (OpenTofu `bpg/proxmox` import) — deferred 2026-12-12.
