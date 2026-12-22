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
make stacks-check HOST=vm-125                   # omit HOST to check every stack host
make deploy-stacks HOST=vm-125 STACK=vikunja    # apply one stack
```

Each stack is first built complete in a temporary directory on the target and
validated there with `docker compose config`, using the new `.env`. Nothing in
the live directory changes unless that passes, and `--check` validates the new
files, not the live ones. Then, per stack (`roles/compose_stack`):

- anything changed: `up -d`. Compose recreates what its model changed: the
  compose file, `.env` (environment), image tags, extends files; a service
  with `network_mode: service:<parent>` (qBittorrent behind gluetun) is
  recreated with its parent. The plan names, per service, image /
  environment / other changes, new services and removed ones (never values);
- a build input changed (anything under a service's `build.context`):
  `up -d --build`;
- a config file changed: the services that declare it restart
  (`x-homelab-on-change: {restart: [path, dir/]}` in compose.yaml). A restart,
  not a reload: a single-file bind mount keeps the old file until then. A
  service that shares the namespace follows via `depends_on: {<parent>:
  {restart: true}}`. Files that need nothing are listed in the top-level
  `x-homelab-no-restart`. A changed file nobody declares fails the deploy
  (and `--check`); `make policy` reports it before that;
- removed services' containers (orphans) are listed, and removed only with
  `-e compose_stack_remove_orphans=true`.

Each deploy holds the lock `/var/tmp/compose-<stack>.deploy/` (one deploy per
stack; a second is refused before it changes anything) with that run's
rollback copy: the managed files, their sha256 manifest and the list of files
the deploy adds. Afterwards every service must be running and healthy within
180 s (`compose_stack_verify_timeout`); one that was already unhealthy before
the deploy is reported but not used to judge it. On any failure after the
lock (a write, `up`, a restart, health) the files are restored, checked
against the manifest, the stack is brought back up and its health verified;
the play fails and later stacks on that host are skipped.

- rollback verified: the lock and copy are removed;
- rollback NOT verified: they stay and every deploy of that stack is refused.
  Recovery uses the saved files even if the next release has broken template secrets.
  Look at the stack, then `make stack-recover HOST=<h> STACK=<s>` restores the
  copy again, verifies it, and removes the lock. By hand: `cd <live dir> &&
  tar -xpf /var/tmp/compose-<s>.deploy/files.tar`, delete the paths listed in
  `created`, `sha256sum -c /var/tmp/compose-<s>.deploy/manifest.sha256`,
  `docker compose up -d`, then remove the directory.

Restarting OpenBao (a change under its `config/`) seals it: unseal afterwards.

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
make status                     # local snapshot, no host connections
make check CHECK=caddy          # refresh one log, leave nightly metrics alone
make ansible-health HOST=lxc-114 # failed units, containers and disk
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

### Template secrets

`*.j2` files in a stack are filled from `~/.secrets/docker-<stack>.tmpl.yml` on
burndev, a YAML mapping with every value quoted:

```yaml
NAME: "value"
```

Inside double quotes write `"` as `\"` and `\` as `\\`. Whole `.env` files
(`docker-<stack>.env`) keep their format.

**Migrating the old `.tmpl.env` files (once, before the next deploy of those
stacks; their deploys fail until then):**

```bash
iac/ansible/.venv/bin/python scripts/migrate-stack-secrets.py
```

```bash
make stacks-check
```

It writes each `.tmpl.yml` beside the old file, confirms the values read back
identical and prints only file names and counts. An existing `.tmpl.yml` is
left as it is: `ALREADY` if it holds the same values, `FAILED` if it does not
(compare the two files by hand). `make stacks-check` must show
no change to the templated files. Only then delete the `.tmpl.env` files, and
delete `scripts/migrate-stack-secrets.py` and `scripts/legacy_dotenv.py` in the
next commit.

### Secrets backup

The nightly burndev config backup also writes an encrypted copy of
`~/.secrets/`, `secrets/homelab.env` and `iac/kubernetes/secrets.yaml` to
`backups/hosts/burndev/secrets/` on the NAS (30 kept). burndev holds only the
public key, so it cannot decrypt them. A failure shows as a failed
`burndev-config` backup. Until the public key is installed it logs
`NOT CONFIGURED` and backs up no secrets.

**Set up once, on a trusted machine that is not burndev:**

```bash
gpg --quick-generate-key homelab-secrets-backup future-default default never
```

```bash
gpg --armor --export-secret-keys homelab-secrets-backup > homelab-secrets-PRIVATE.asc
```

```bash
gpg --armor --export homelab-secrets-backup > secrets-backup.asc
```

Give the key a passphrase. Store `homelab-secrets-PRIVATE.asc` and the
passphrase where they survive losing burndev **and** OpenBao: a password
manager that does not depend on this homelab, or paper or a USB stick kept
apart. Then delete the exported file.

Separately, keep the OpenBao unseal keys and root token from
`~/.secrets/openbao-init.json` in that same independent place. Do not rely
on the encrypted backup as their only copy.

**Install the public key (copy it to burndev first):**

```bash
sudo install -D -o root -g root -m 644 secrets-backup.asc /etc/homelab/secrets-backup.asc
```

```bash
sudo bash scripts/deploy-burndev-jobs.sh --apply
```

```bash
sudo bash -c 'cd /opt/homelab/current && NAS_ROOT=/mnt/syn bash scripts/backup-burndev-config.sh'
```

**Prove a restore** (after setup, then every few months), on the machine with
the private key:

```bash
mkdir -m 700 restored && gpg --decrypt secrets-<time>.tar.gpg | tar -x -C restored
```

Compare a file or two with the originals, then delete `restored/`.

### Check a Proxmox guest

```bash
ssh root@pve-core pct status <vmid>
ssh root@pve-core pct config <vmid>
```

### Check k3s workloads

```bash
ssh npburney@k3s-core sudo kubectl get pods -A
```

### k3s: maintenance lease and workloads a backup left down

The backup, `deploy-k8s.sh` and the Proxmox update playbooks each hold the
lease `kube-system/homelab-maintenance` while they change the cluster, so they
never overlap. A deploy refuses with exit 75 while it is held:

```bash
ssh npburney@k3s-core sudo kubectl -n kube-system get lease homelab-maintenance \
  -o jsonpath='{.spec.holderIdentity} since {.spec.acquireTime}{"\n"}'
```

A lease left by a run that died expires on its own (backup 2 h, deploy 30 min,
node update 4 h). Delete it by hand only after checking that nothing runs.

The backup records what it stopped on the objects themselves: annotation
`homelab.burney.network/backup-replicas=<n>` (Deployments, StatefulSets) or
`homelab.burney.network/backup-suspended=true` (CronJobs, Jobs). The next
backup restores them before anything else; to do it now (no NAS needed):

```bash
ssh root@pve-core pct exec 115 -- bash /opt/homelab/current/scripts/backup-app-data.sh --k3s-recover
```

A `NEEDS ATTENTION` line means someone changed that workload while it was
scaled down. Nothing was overwritten: choose the count, set it, then remove
the annotation with the `kubectl annotate ... backup-replicas-` the line prints.

### Check burndev NFS export

```bash
ssh burndev sudo exportfs -v
ssh burndev systemctl status nfs-server
ssh burndev df -h /data/pool
```

### Diagnose an app-data backup

On burndev, run `make app-backup-check` for all planned targets or
`make app-backup-check VMID=114` for one guest. This reads the NAS without
starting a backup. To verify the files too, run
`python3 /opt/homelab/current/scripts/check-app-data-freshness.py --all --verify`
as root on the runner (CT 115): only its root can read the k3s copies.

- For a missing target, compare `python3 scripts/backup_plan.py run` with the inventory.
- For a failed copy, read `/var/log/backup-app-data.log` on the runner (LXC 115).
  Check the first warning for that target. A carried copy comes from an earlier point.
- If the targets succeeded but the run failed, check the end of that log for
  snapshot creation or pruning errors. The runner uses the NAS as UID 100000.

### Move a Compose stack to the Docker VM

A new Docker host first needs `rsync` (the Debian cloud image has none) and the
runner's public key (`/root/.ssh/id_ed25519_backup.pub` on LXC 115) in root's
`authorized_keys`. Without them its app-data backup fails.

1. In the repo: move the stack's folder to `iac/docker/docker/` (keep
   `live-path`, so the project name stays), pin the image to the running
   digest, and move its stack and backup source in `hosts.yml`. Update the
   Caddy upstream, `network.yml` and `services.yml`. `make validate`.
2. On the old host: `docker compose down`, never `-v`. Its folder is the
   rollback copy.
3. Copy the folder, its named volumes and any data it binds from elsewhere, with
   numeric owners, and compare checksums before the first start. Then
   `make deploy-stacks HOST=vm-125 STACK=<stack>` and
   `bash scripts/deploy-caddy.sh --apply`.
4. Commit, then `bash scripts/deploy-backup-runner.sh` the same day: the runner
   uses its own copy of `hosts.yml`, and until then it keeps backing up the old
   host's folder.
5. After the next backup: `check-app-data-freshness.py --vmid 125`, restore the
   stack to a side folder (next section) and compare it with the live one.
6. Reboot the old host and check that the stack stays down there.

Roll back: stop it on the VM; if it has new data, copy that back; start it on
the old host; revert the commit, then redeploy Caddy and the runner.

### Docker VM template

Template 9000 `docker-template` on pve-exu: Debian 13 cloud image, the `ansible`
account and `playbooks/docker-vm.yml`. It is not backed up; rebuild it like this.

Build, on pve-exu (`KEY` is a file with your public SSH key; pick a free IP):

```bash
qm create 9000 --name docker-template --ostype l26 --cores 4 --memory 4096 \
  --cpu x86-64-v2-AES --agent enabled=1 --scsihw virtio-scsi-pci \
  --net0 virtio,bridge=vmbr0 --ide2 local-lvm:cloudinit --boot order=scsi0 \
  --scsi0 local-lvm:0,import-from=/var/lib/vz/template/iso/debian-13-genericcloud-amd64.qcow2 \
  --ciuser npburney --sshkeys KEY --ipconfig0 ip=192.168.1.74/24,gw=192.168.1.1
qm disk resize 9000 scsi0 20G && qm start 9000
```

Then on burndev, from `iac/ansible`, once `cloud-init status --wait` on the VM
returns (first-boot updates). The first SSH login must accept the new host key
(`ssh -o StrictHostKeyChecking=accept-new npburney@192.168.1.74 true`):

```bash
K=~/.ssh/id_ed25519_npburney_burndev
.venv/bin/ansible-playbook -i 192.168.1.74, -u npburney --private-key $K playbooks/bootstrap-ansible-user.yml
.venv/bin/ansible-playbook -i 192.168.1.74, -e @inventory/group_vars/all.yml -e docker_vm_hosts=all playbooks/docker-vm.yml
```

Remove what must be unique per VM, on the VM as root, then convert it:

```bash
systemctl stop docker.socket docker containerd
rm -f /var/lib/docker/engine-id /etc/ssh/ssh_host_* /var/lib/systemd/random-seed
apt-get clean
cloud-init clean --logs --machine-id --configs all
poweroff
```

```bash
qm set 9000 --delete ipconfig0 && qm template 9000
```

On burndev: `ssh-keygen -R 192.168.1.74`. Built and tested 2026-12-20: a clone
got its own machine-id, Docker ID and SSH host key, `docker-vm.yml` changed
nothing, and autoheal deployed healthy with no drift.

### New Docker VM from the template

1. `qm clone 9000 <id> --name <name> --full`, `qm set <id> --ipconfig0
   ip=<ip>/24,gw=192.168.1.1 --onboot 1`, `qm disk resize <id> scsi0 <size>G`,
   `qm start <id>`. The root filesystem grows and updates install on first boot.
   Accept its host key once: `ssh -o StrictHostKeyChecking=accept-new
   ansible@<ip> true`.
2. In the repo: the guest in `hosts.yml` (docs/howto-add.md), and `vm-<id>` in
   `docker_vms` and `rsyslog_forwarders` in `groups.yml`. Copy
   `host_vars/vm-125.yml` to `vm-<id>.yml`.
3. From `iac/ansible`, with `--limit vm-<id>`: `playbooks/docker-vm.yml`,
   `playbooks/rsyslog-forwarder.yml`. Then `make deploy-stacks HOST=vm-<id>`.

Rebuilding VM 125 also needs the NAS mount below and the nsfwtag timer
(`/opt/nsfwtag` and its units, from the VM's backup).

### Move a stack to /opt/docker on the same VM

1. In the repo: `live-path` and the backup source in `hosts.yml`.
   `make validate`.
2. On the VM: `docker compose down` in the old folder (never `-v`),
   `cp -a` it to `/opt/docker/<stack>`, rename the copy's compose file to
   `compose.yaml`, and compare the two. The same folder name keeps the project
   name and its named volumes.
3. `make deploy-stacks HOST=vm-125 STACK=<stack>`, then `docker compose up -d`
   in the new folder: the deploy starts nothing when the copied files already
   match. Check the app. Commit, then `bash scripts/deploy-backup-runner.sh`.
4. After the next backup, restore the stack from the new path and compare. Then
   delete the old folder, and on LXC 115 its copy in
   `backups/homelab/current/docker/docker/`: the backup never removes it, so it
   would look current in every new recovery point.

Roll back before step 4: `docker compose down`, start the old folder, revert.

### NAS folders on the Docker VM

Only stash uses one: its library. `/etc/fstab` on VM 125 (needs `nfs-common`):

```
192.168.1.11:/volume1/homelab/homes/npburney/stash /srv/stash nfs rw,vers=4.1,_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30 0 0
```

`/srv/stash` is an automount (`findmnt /srv/stash` shows autofs, then nfs4).
If the NAS is down, Docker and the other stacks start; stash may start too, but
reading the library fails after the 30 s mount timeout. It does not see an empty
folder, unless the automount itself is missing (no autofs line in `findmnt`).
Not tested with the NAS actually down. Once `ls /srv/stash` works again,
restart stash. The library is not in any backup.

### Restore app data from a recovery point

App-data recovery points live under `backups/homelab/snapshots/<point>/` on
the NAS (one per day, 7 daily + 4 weekly). Run these on LXC 115 (the runner,
from `/opt/homelab/current`) or on burndev from the checkout with
`NAS_ROOT=/mnt/syn`. Nothing is written until `--apply`.

```bash
bash scripts/restore-app-data.sh list
bash scripts/restore-app-data.sh verify                 # newest point; read-only
bash scripts/restore-app-data.sh restore latest guest:docker /opt/docker/paperless
bash scripts/restore-app-data.sh restore latest guest:docker /opt/docker/paperless --apply
```

Files are restored **beside** the live path (`<path>.restored-<ts>`); a
destination that exists, or lies inside the live path, is refused. Ownership
from the `.owners` manifest is applied (as root, or `sudo -n` for a non-root
login) and then checked path by path; `.owners` stays there if any path
differs. Other sources: `volume:<name>` (a docker volume, beside its
`_data`) and `sqlite:/path/to.db` (the snapshot beside the database, then
`PRAGMA integrity_check` on the host). To put them in use:
stop the stack (`docker compose stop`), move the live directory aside, move
the restored one into place, start the stack, check the app, then delete
the old copy. Postgres: `restore latest postgres:<label> --apply` copies the
newest dump to `/root/restore-<label>-<ts>.sql` on the database host; load it
with `psql` into a database the app is not using yet, check it, then switch.
k3s PVC data is restored by hand from `k8s/<node>/`. So is a stack that has
since moved, from a point before its move: its folder is
`docker/<old label>/` there.

### Restore drill (monthly, isolated, one sampled target)

On the 3rd of each month at 05:30 the runner runs `restore-app-data.sh
drill`: it restores one target of the newest point (a different one each
month) into `/var/tmp/homelab-restore-drill/` on the runner, never onto the
host the data came from, and checks that every path in `.owners` came back
with its owner, SQLite snapshots pass `PRAGMA integrity_check`, and Postgres
dumps are complete pg_dump files. Dumps are not loaded (there is no isolated
database server), and it needs room for one copy of the target. The result
goes to `backups/homelab/restore-drill.json` and Prometheus
(`homelab_restore_test_*`; alert `restore-test-stale` after 35 days, paused
like the others). A drill says one sampled target was restorable from one
point; it is not a verification of every backup, and `verify` (read-only,
every target of a point) is not a restore. By hand:

```bash
bash scripts/restore-app-data.sh drill                       # newest point, this month's target
bash scripts/restore-app-data.sh drill --target guest:docker
```

### Manual restore tests (after a backup change, and once a year)

The drill neither loads a database dump nor restores a guest image. Test both
by hand. Nothing here touches the production guest or database.

**Load a Postgres dump** on burndev into a throwaway container with no network:

```bash
D=/mnt/syn/backups/homelab/snapshots/<point>/postgres/paperless/<dump>.sql
docker run -d --name pgrestoretest --network none -e POSTGRES_HOST_AUTH_METHOD=trust postgres:18
docker exec pgrestoretest psql -U postgres -c "create role paperless login" -c "create database paperless owner paperless"
docker exec -i pgrestoretest psql -U postgres -d paperless -v ON_ERROR_STOP=1 -q < "$D"
docker rm -f pgrestoretest
```

Before removing it, compare a few row counts (documents, tags, users,
`django_migrations`) with the live database inside `begin read only`.

**Restore a guest** to a spare VMID on node-local storage. Remove its network
interface **before it boots**, and check `pct config` for bind mounts (`mpN`),
devices (`devN`, `lxc.*` entries) and HA membership:

```bash
pct restore 9101 syn-backups-gpu:backup/<vzdump-lxc-101-...>.tar.zst --storage local-lvm --unique 1 --hostname caddy-restoretest --onboot 0
pct set 9101 --delete net0
pct config 9101
pct start 9101    # check services and data, then:
pct stop 9101 && pct destroy 9101 --purge
```

Last passed (2026-12-17):
- App-data drill `guest:archives`: 217 paths, owners and SQLite integrity ok.
- Paperless dump: loaded with no errors, 75 tables, row counts matched live.
- CT 101 (caddy) vzdump: restored in 10 s, booted without a network, Caddyfile
  and `/var/lib/caddy` matched production, `caddy validate` passed. Destroyed
  afterwards.

Last passed (2026-12-19):
- App-data `guest:docker` (tasks-md): contents, owners and modes matched live,
  and a container without a network served the copy.
- VM 125 (docker) vzdump: restored with `qmrestore`, booted without a network,
  and Docker, autoheal and tasks-md came up healthy. Destroyed afterwards.

### Before updating guests

`make ansible-proxmox-update` refuses to start unless the selected guests
have a fresh vzdump image (`scripts/check-backup-freshness.py`) **and** their
app data is a fresh copy in a verified recovery point
(`scripts/check-app-data-freshness.py --verify`, run as root on the backup
runner). Overrides, for one run only: `-e proxmox_update_require_fresh_backup=false`,
`-e proxmox_update_require_fresh_app_data=false`.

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
