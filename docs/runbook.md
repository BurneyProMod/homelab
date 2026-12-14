# Runbook

## Before any change

1. Check branch: `git status -sb`
2. Review inventory diff: `git diff inventory/`
3. Run validation: `make validate`
4. For live changes, confirm current state on the host before trusting docs.

## Common procedures

### Validate the repository

```bash
make validate      # lint, policy, inventory, render check, k8s parse
make audit         # live state vs repo (read-only); report in audit/latest-drift.md
```

### Deploy or check Compose stacks

```bash
make stacks-check                               # drift only, all hosts
make deploy-stacks HOST=lxc-112 STACK=vikunja   # apply one stack
```

A stack whose compose file or `.env` changed is `up -d`'d (only changed
containers are recreated). A stack where only a mounted config file changed is
restarted.

### Self-healing: what restarts what

| Failure | Handled by |
|---------|-----------|
| Container exits | Docker `restart: unless-stopped` |
| Container hangs (healthcheck fails) | `autoheal` container on each Docker host (restarts within ~1–2 min) |
| qBittorrent loses gluetun's VPN namespace | its healthcheck fails → autoheal restarts it into the new namespace |
| caddy / keepalived crash (CTs 101/103) | systemd `Restart=on-failure` drop-in |
| Docker, k3s, node-exporter, PVE daemons crash | their own units already restart |
| Guest with onboot=1 fails to start at node boot | `homelab-guest-autostart.timer` on each node, first 30 min after boot |
| k3s pod hangs | liveness probe; readiness probe keeps a broken pod out of service |

Nothing re-applies configuration automatically. Drift is reported, not fixed.

To keep a guest stopped during the boot window, add its VMID to
`/etc/homelab/autostart-ignore` on its node. Logs:
`journalctl -t homelab-guest-autostart`.

### Nightly health check

`scripts/homelab-health-check.sh` runs at 05:30 from npburney's crontab on
burndev (`iac/backup/burndev-user.cron`). Per-check logs are in
`~/.local/state/homelab/health/`. Results go to Grafana (rule group
`homelab-health`). Run one check by hand:

```bash
bash scripts/homelab-health-check.sh caddy k8s
```

One-time setup (root) so the metrics file is writable by npburney:

```bash
sudo install -o npburney -g npburney -m 644 /dev/null /var/lib/node-exporter/textfile_collector/homelab_health.prom
```

### OpenBao after a restart

OpenBao (CT 110) has no auto-unseal: after any restart it is sealed until
unsealed with 2 of its keys (`~/.secrets/openbao-init.json` on burndev):

```bash
ssh pve-core pct exec 110 -- docker exec -it openbao bao operator unseal -address=http://127.0.0.1:8200
```

### Edit secrets

```bash
chmod 600 secrets/homelab.env
$EDITOR secrets/homelab.env
```

Never commit `secrets/homelab.env`.

### Check a Proxmox guest

```bash
ssh root@pve-core pct status <vmid>
ssh root@pve-core pct config <vmid>
```

### Check k3s workloads

```bash
ssh npburney@k3s-core sudo kubectl get pods -A
```

### Check burndev NFS export

```bash
ssh burndev sudo exportfs -v
ssh burndev systemctl status nfs-server
ssh burndev df -h /data/pool
```

## Emergency contacts

- Git authority and secrets: `burndev`
- Router/DNS/DHCP: `opnsense` (192.168.1.1)
- NAS: `synology` (192.168.1.11)
- Edge proxy VIP: 192.168.1.10

## Recovery priorities

1. OPNsense and DNS
2. Synology (backups and NFS)
3. Caddy pair (public access)
4. Authentik + LLDAP (SSO)
5. Irreplaceable data services: Immich, Paperless, Actual Budget, Trilium
