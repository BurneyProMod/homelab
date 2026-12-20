# How to add things

Every change starts in `inventory/hosts.yml` and ends with `make validate`.

## A Compose stack on an existing host

1. Create `iac/docker/<host>/<stack>/compose.yaml`. `<host>` is the guest
   `name` (LXCs) or host `id` (physical hosts) from `inventory/hosts.yml`.
2. Write the absolute path the compose file will have on the host into
   `iac/docker/<host>/<stack>/live-path`, e.g. `/opt/docker/<stack>/compose.yaml`.
3. Each service needs `restart: unless-stopped` and a `healthcheck:` (test it
   inside the running container first). If that is impossible, add an
   exemption with a reason to `iac/docker/policy.yml`.
4. Secrets:
   - Whole `.env` → `~/.secrets/docker-<stack>.env` on burndev; commit a
     `.env.example` with key names only.
   - Secrets inside a config file → rename it `<file>.j2`, use
     `{{ stack_secrets.KEY }}`, put `KEY: "value"` in
     `~/.secrets/docker-<stack>.tmpl.yml`.
5. Add the stack to the host's `stacks:` list in `inventory/hosts.yml`.
6. If the stack holds data, add its directory to the host's
   `backup: {sources: [...]}` (`make inventory-lint` shows it is accepted).
7. `make validate`, then `make deploy-stacks HOST=<inventory host> STACK=<stack>`.
   The inventory host is `lxc-<vmid>`, `vm-<vmid>` or the physical host id.
8. If backup fields changed: `bash scripts/deploy-backup-runner.sh`.

A stack used on many hosts goes in `iac/docker/_shared/<stack>/`. A host can
override it with its own `iac/docker/<host>/<stack>/`.

## A Proxmox guest

1. Create it in Proxmox (one guest per role; local-lvm root disk preferred).
   A Docker VM: docs/runbook.md "New Docker VM from the template".
2. Add it under `guests.lxc` or `guests.vm` in `inventory/hosts.yml` with id,
   name, node, state, onboot, vcpu, ram_mb, root_disk, ip, workload, `role`
   and `backup:` (`null` = vzdump image only). Give it a static IP if it will
   be backed up (`scripts/backup_plan.py` refuses DHCP for backup targets).
3. Add its VMID to the node's vzdump job (`/etc/pve/jobs.cfg`).
4. `make validate && make audit`: the audit must show no drift
   for the new guest.
5. Bootstrap the `ansible` account: `playbooks/bootstrap-ansible-user.yml`.

## A physical host

1. Add it under `physical_hosts` in `inventory/hosts.yml` (id, ip, hardware,
   os, role, verified). Add `ssh_user`, `stacks` and `backup` if they apply.
2. Add an SSH alias on burndev and a `host_vars/<id>.yml` for any connection
   quirks (see `iac/ansible/inventory/host_vars/`).
3. Add it to `scripts/audit/collect.sh` (`HOSTS=`) so the nightly audit probes it.
4. Add its IP to the blackbox ICMP job in
   `iac/docker/kwsdisplay/monitoring/prometheus/prometheus.yml`.

## A k3s app

1. Add the Deployment/Service/PVC to `iac/kubernetes/apps/<namespace>.yaml`
   with liveness (tcpSocket) and readiness (httpGet on a health path) probes.
2. Secret keys go in `iac/kubernetes/secrets.example.yaml`; values in the
   untracked `iac/kubernetes/secrets.yaml`.
3. `make validate && bash scripts/deploy-k8s.sh && bash scripts/check-k8s-drift.sh`.

## A systemd unit that must restart on failure

Add it to `systemd_restart_units` in the host's or group's vars
(`iac/ansible/inventory/group_vars/<group>.yml`), add the play's hosts in
`playbooks/systemd-restart-policy.yml` if needed, and run that playbook.
