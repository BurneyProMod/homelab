# HA Caddy front-end — config source of truth

Reverse proxy config for the two-node HA Caddy pair that fronts all homelab
web services. Live as of 2026-08-07.

## Architecture

- **Nodes**: caddy 103 (pve-core, 192.168.1.42, keepalived prio 150) + caddy 101
  (pve-gpu, 192.168.1.40, prio 100), both Debian 13, caddy 2.11.9 (built with
  `caddy-dns/cloudflare`, installed at `/usr/local/bin/caddy`), identical `Caddyfile`.
- **VIP**: keepalived shares **192.168.1.10** (VRRPv3, unicast, no auth).
  Failover ~8s verified both directions.
- **Names**: all services live on `*.burney.network`. LE certs via Cloudflare
  DNS-01 (TXT only — no public A records, no WAN exposure). Both nodes issue and
  renew independently.
- **Access**: LAN `192.168.1.0/24` + WireGuard `10.8.0.0/24` + loopback only;
  Caddy returns 403 for anything else. OPNsense allows no WAN -> VIP.
- **TLS resolvers**: the DNS challenge uses `1.1.1.1` so certmagic can find the
  zone SOA (OPNsense has no SOA for burney.network) and see Cloudflare writes.

## Deployment

Use the repository as the source of truth:

```bash
# Stage config on both nodes (no service restart)
bash scripts/deploy-caddy.sh

# Apply staged config by reloading services
bash scripts/deploy-caddy.sh --reload
```

`scripts/deploy-caddy.sh` copies the `Caddyfile`, helper scripts, systemd units,
and per-node `keepalived.conf` from this directory to LXC 103 and 101. It
installs `/etc/caddy/caddy.env` from `~/.secrets/docker-caddy.env`, validates
the Caddyfile, and optionally reloads services. The systemd drop-in uses the
custom binary for start and reload and omits `--environ`, which otherwise logs
the environment (including secrets) at startup.

Secrets (`CLOUDFLARE_API_TOKEN`, `PI_BASIC_AUTH_HASH`) live in
`~/.secrets/docker-caddy.env`. Use `config/caddy/env.example` as a template.
Values containing `$` must be single-quoted so bash/systemd do not interpret
the dollar signs.

The `pi.burney.network` block loads the basic-auth hash via
`{$PI_BASIC_AUTH_HASH}`. Caddy's `basic_auth` directive uses bcrypt by default.

### Manual deployment steps (for rebuilds)

1. Build caddy with the cloudflare module (both nodes):
   `xcaddy build --with github.com/caddy-dns/cloudflare`, install to
   `/usr/local/bin/caddy`. Keep the apt-owned `/usr/bin/caddy` separate so
   package upgrades cannot replace the custom service binary.
2. Copy `Caddyfile` to `/etc/caddy/Caddyfile` on both nodes.
3. Copy secrets to `/etc/caddy/caddy.env` on both nodes (chmod 600). Load via
   `EnvironmentFile=/etc/caddy/caddy.env` in the caddy unit drop-in.
4. Deploy `keepalived.conf` per node (see `keepalived.conf.example`) +
   `check_caddy.sh` to `/usr/local/sbin/`.
5. Deploy `crossroutes.sh` + `crossroute.service` (systemd oneshot) so each node
   reaches the sibling node's isolated net during failover. Requires
   `net.ipv4.ip_forward=1` on pve-core.
6. `systemctl enable --now caddy keepalived crossroute` on both nodes.

## DNS

Internal (OPNsense Unbound): single wildcard override `*` / `burney.network` ->
192.168.1.10 (split-horizon). Do NOT add other host overrides inside
`burney.network` — Unbound crashes on a record inside a wildcard redirect zone.

Public (Cloudflare): no A records needed for service names (DNS-01 uses TXT
only). Existing `trilium.burney.network -> <WAN-IP>` A record predates this
setup and should be removed to keep the no-WAN guarantee airtight.

## Notes

- `pve.burney.network` -> Proxmox web UI (192.168.1.30:8006, upstream TLS not
  verified). `pi.burney.network` -> pi-agent (10.31.0.2:43121) with basic auth.
- OpenBao is served on both :80 and :443.
- Previously used a step-ca internal CA (Burney Home CA, retired) with a
  master->backup cert-sync timer; superseded by the public-cert architecture.
- App base URLs: most apps serve on the request host, so no per-app renames were
  needed. Fix any app that redirects back to a `.lan` name reactively.
