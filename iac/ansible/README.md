# Ansible

Host configuration, health, and Proxmox update playbooks. Run from this directory unless a command is shown from the repository root.

## Layout

- `ansible.cfg`: inventory `inventory/homelab.py` + `inventory/groups.yml`,
  collections from `./collections` only.
- `inventory/homelab.py`: the inventory. Every host and address comes from the
  repository's `inventory/hosts.yml` (the single source): physical hosts by id
  (group `physical`, cluster nodes also in `proxmox`), Proxmox guests as
  `lxc-<vmid>` / `vm-<vmid>`. See "Inventory".
- `inventory/groups.yml`: role groups (`caddy`, `apps`, `k3s`, ...) by host name
  only, plus `windows` and `unmanaged` (synology, opnsense: no SSH management).
- `inventory/host_vars/`: per-host connection quirks.
  - `burndev`: the controller, `local` connection.
  - `kwsdisplay`, `kws-rpi-1`: `npburney` (no `ansible` account there).
  - `homeassistant`: HA SSH add-on as root (Alpine, no Python), so only `raw` works.
  - `tvpc`: Windows over OpenSSH (PowerShell shell, `ansible.windows` modules).
- `playbooks/ping.yml`: reachability check for all hosts.
- `playbooks/health.yml`: read-only Linux health report covering hostname, OS,
  uptime, memory, root disk, pending reboot, upgradable packages (from cached
  apt lists) and failed systemd units. Fails a host above 85% root disk.
- `playbooks/update-proxmox.yml` and `roles/proxmox_guest_update/`: rolling apt
  and running Docker Compose updates for Proxmox guests. A preflight play first
  refuses to continue unless every selected guest has a vzdump backup newer than
  28h (`scripts/check-backup-freshness.py`, asked of the cluster directly).
  Override for one run with `-e proxmox_update_require_fresh_backup=false`.
- `playbooks/update-proxmox-nodes.yml`: rolling apt dist-upgrade and reboot of
  the Proxmox nodes themselves, one node at a time (see "Proxmox node updates").
- `playbooks/proxmox-scrutiny-collector.yml`: systemd drop-in that makes the
  nodes' `scrutiny-collector.service` retry every 30s (max 10 in 10 min) instead
  of failing when Scrutiny (CT 124) or the node's network is not up yet.
- `roles/k3s_node_maintenance/`: drain and restore tasks wrapped around each
  k3s server's update by the VM play of `update-proxmox.yml`.
- `playbooks/proxmox-vzdump.yml`: node-local `/etc/vzdump.conf` (local
  `tmpdir` for suspend-mode LXC backups), with a free-space check. Run as
  `ansible`. `make ansible-proxmox-vzdump-check` / `make ansible-proxmox-vzdump`.
- `requirements.txt` and `requirements.yml`: pinned controller Python packages
  (installed into `.venv`) and collections (installed into `collections/`).
  `make ansible-deps` creates both; every Make target runs `.venv/bin/ansible*`.
  Neither the system `ansible` nor `~/.ansible/collections` is used.

- `playbooks/bootstrap-ansible-user.yml` with `inventory/bootstrap.yml`: one-off
  creation of the privileged `ansible` user (key-only, passwordless sudo).
  `bootstrap.yml` is the one file that repeats addresses (it must log in before
  the `ansible` account exists); `make validate` fails if any of them is not
  recorded in `inventory/hosts.yml`. Run it from a machine that already has
  root/sudo access:
  `ansible-playbook -i inventory/bootstrap.yml playbooks/bootstrap-ansible-user.yml --ask-become-pass`
- `playbooks/archive/`: one-off playbooks whose premise no longer holds, kept
  for reference only (see its README). Do not run them.
- `files/ansible_authorized_keys`: public keys allowed to log in as `ansible`.

## Accounts

What each path actually logs in as (checked from burndev, 2026-12-11):

| Path | Login | Key | Notes |
| --- | --- | --- | --- |
| Ansible: Proxmox nodes, LXCs (`pct` on their node), k3s VMs | `ansible` (`ansible_admin_user`) | `ansible_admin_key` | Every playbook, read-only or changing. Passwordless sudo. Keys from `files/ansible_authorized_keys`. |
| Ansible: `kwsdisplay`, `kws-rpi-1` | `npburney` | `id_ed25519_npburney_burndev` | Read-only playbooks (ping, health); no `ansible` account there (decided 2026-12-11). |
| Ansible: `burndev` | local | | The controller. |
| Ansible: `homeassistant` | `root` | `homeassistant_ed25519` | `raw` only. |
| Ansible: `tvpc` | not working | | SSH answers but burndev has no verified host key for it (2026-12-11). |
| `pve-core`/`pve-exu`/`pve-gpu` SSH aliases (`~/.ssh/config`) | `root` | `id_ed25519_npburney_burndev` | Interactive admin; `scripts/check-backup-freshness.py` default. Not used by Ansible. |
| `svc-agent` | not used from burndev | | The account exists on the hosts and never gets sudo, but burndev holds no key for it and `~/.ssh/homelab-agents.conf` is absent. |

## Inventory

One source: the repository's `inventory/hosts.yml`. `inventory/homelab.py`
turns it into hosts; `inventory/groups.yml` only names hosts; `host_vars/`
and `group_vars/` only hold connection settings. `make validate` runs
`scripts/check-ansible-inventory.py`, which fails when `groups.yml` or
`host_vars/` names a host that is not recorded, or `bootstrap.yml` uses an
address that is not recorded (DHCP guests: `ip_observed`).

## Proxmox guest updates

The update inventory names guests `lxc-<vmid>` and `vm-<vmid>`. LXCs use
`community.proxmox.proxmox_pct_remote` through their recorded Proxmox node as
the `ansible` admin user; they do not need guest SSH or interactive `pct enter`.
VMs use SSH straight to the guest as the same `ansible` user with sudo. Only
running guests are targeted, and both guest types update serially.

The inventory reads guests from the repository's `inventory/hosts.yml`, then
asks the cluster (`pvesh /cluster/resources`, as `ansible` on the first node
that answers) where each guest really is and whether it is running. Live state
wins, so an HA guest that moved node is reached through its current node. Any
other difference from the records (wrong node, wrong state, unrecorded or
missing guest) is printed as a `homelab inventory:` warning: fix the records
rather than ignoring it. If no node answers, the inventory fails (and with
`unparsed_is_failed` in ansible.cfg, so does the play): where guests run is
then unknown. `HOMELAB_INVENTORY_LIVE=0` skips the query and uses the recorded
values (used by `make validate`; set it yourself only knowingly). Group
`k3s_guests` holds the guests with `role: k3s`.

k3s servers (an active `k3s` service) get `roles/k3s_node_maintenance` around
their update, one node at a time: refuse unless every node is Ready and none
is cordoned and `/readyz` passes; cordon and drain; update; optionally reboot
(`-e k3s_maintenance_reboot=true`, only while drained); wait for the node to be
Ready; uncordon; wait until every pod in the cluster runs again. Apps on
`local-path` volumes are pinned to their node and are down while it is
drained. If a drain or update fails the node is left cordoned on purpose;
`k3s kubectl uncordon <node>` once the cause is understood.

The role performs a Debian `dist` upgrade and updates every currently running
Docker Compose project reported by `docker compose ls`. Configured Compose image
tags are pulled and applied with a running/health wait; pinned tags are not
rewritten to newer versions. It does not start stopped guests
or Compose projects, remove volumes or orphans, prune images, reboot guests (except a drained
k3s node with `-e k3s_maintenance_reboot=true`),
update Proxmox nodes, or change Kubernetes workload manifests. It fails when a
new systemd unit enters the failed state. A required guest reboot is reported
for normal maintenance follow-up.

From the repository root:

```bash
make ansible-deps                 # create/update .venv and collections/
make ansible-proxmox-ping         # verify every running guest connection
make ansible-proxmox-update-check # check-mode preview; does not pull images
make ansible-proxmox-update      # apply apt and Compose updates
```

To preview or update only selected guests, run the playbook directly from `iac/ansible`:

```bash
.venv/bin/ansible-playbook playbooks/update-proxmox.yml --check --limit lxc-118
.venv/bin/ansible-playbook playbooks/update-proxmox.yml --limit lxc-118
.venv/bin/ansible-playbook playbooks/update-proxmox.yml --limit 'proxmox_guests_running:!lxc-113'
```

The last example excludes a guest temporarily; it does not change its recorded
inventory state. Set `proxmox_guest_update_apt: false` or
`proxmox_guest_update_compose: false` in host/group vars only when a guest needs
a persistent update policy exception.

## Proxmox node updates

`playbooks/update-proxmox-nodes.yml` upgrades and reboots the nodes in the
order pve-gpu, pve-exu, pve-core, stopping at the first failure:

```bash
make ansible-proxmox-nodes-update-check   # preflight + apt preview, no reboot
make ansible-proxmox-nodes-update
# one node:
.venv/bin/ansible-playbook playbooks/update-proxmox-nodes.yml --limit pve-exu
```

Per node: require quorum with every node online, no active tasks (open web
consoles are only reported) and backups of the node's guests newer than 28h;
cordon and drain the node's k3s VM (`playbooks/tasks/k3s-*-remote.yml`, run on
that VM); `apt dist-upgrade` with `--force-confold` so local conffiles such as
`/etc/vzdump.conf` are kept; reboot (pve-guests shuts guests down and starts
`onboot` guests; HA freezes CT 102 in place); wait for quorum and for every
guest that was running to run again; uncordon k3s and wait for all pods; fail
on new failed systemd units.

Every guest on a node, including the HA guest CT 102 (local disk, cannot
move), is down while that node reboots.

If a run is interrupted, apt may still be running on the node: wait until
`pgrep -a "apt-get|dpkg"` is empty and `dpkg --audit` is clean. The k3s node
stays cordoned and the preflight refuses to start until it is uncordoned
(`k3s kubectl uncordon <node>`); then re-run with `--limit <node>`.

First run 2026-12-11: PVE 9.2.10 to 9.3.1, kernel 7.0.14-33. The only failure
was `scrutiny-collector.service` on pve-core, which runs once at boot and hit
"no route to host" seconds after boot; it succeeds when re-run, and now
retries on its own (`proxmox-scrutiny-collector.yml`).

## Usage

```bash
cd iac/ansible
.venv/bin/ansible-playbook playbooks/ping.yml
.venv/bin/ansible-playbook playbooks/health.yml
.venv/bin/ansible-playbook playbooks/health.yml --limit k3s
```

Or from the repo root: `make ansible-ping` and `make ansible-health`.

## Notes

- `svc-agent` has no sudo on any host and must stay that way.
- The `ansible/` directory at the repo root is gitignored reference evidence,
  not an inventory. A host joins Ansible by being recorded in the repository's
  `inventory/hosts.yml` (and, for a role group, named in `inventory/groups.yml`).
- Do not copy secrets into Ansible vars; use `lookup('env', ...)` or a vault.
