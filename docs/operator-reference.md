# Operator reference

What you need installed, what each command reads and changes, which file owns
which fact, the exit codes every check uses, and how to roll each kind of
deploy back. Procedures (restore, unseal, updates) are in
[runbook.md](runbook.md); adding things is in [howto-add.md](howto-add.md).

Everything here runs from `burndev ~/dev/homelab`, the authoritative working
tree and the only host with the secrets.

> **burndev's cron runs scripts straight from this working tree.** The branch
> checked out here is what the 04:30 config backup, the 5-minute backup
> metrics and the 05:30 health check execute. Switching branches changes
> production behaviour.

## Required tools

Versions are what burndev runs (2026-12-14). `make validate` needs the first
three rows; nothing in it contacts a host. `make validate-container` needs only
Docker: it builds `tests/Dockerfile`, which pins all of them (plus kubectl and
promtool), and runs `make validate rules-test` there with no network.
`tests/run.sh` exits 2 if a tool it needs is missing.

| Tool | Used by | Install |
|------|---------|---------|
| python3 ≥ 3.11 + PyYAML (3.13.5, 6.0.2) | every `*.py`, including `backup_plan.py` (no PyYAML: it fails with "PyYAML is required" and the backup aborts) | `apt install python3-yaml` |
| Docker CLI + compose plugin (29.10, v5.8) | `check-policy.py` stacks rule (`docker compose config`; missing: exit 2), `make rules-test` (promtool image) | Docker's apt repo |
| ansible-core, ansible-lint, yamllint, shellcheck (2.19, 26.11, 1.38, 0.11) | `make lint`, every playbook | `make ansible-deps` (pinned in `iac/ansible/requirements.txt` / `.yml`, into `iac/ansible/.venv`) |
| kubectl (1.36) with the pinned k3s context | `check-k8s-drift.sh`, `deploy-k8s.sh`, `make audit`, `make k8s-validate-live` | `scripts/lib-context.sh` refuses any other context |
| SSH keys: `~/.ssh/id_ed25519_npburney_burndev` (Ansible, hosts), root on the Proxmox nodes | deploys, drift checks, `make audit` | see `iac/ansible/inventory/group_vars/all.yml` |
| Secrets: `~/.secrets/docker-*.env`, `docker-*.tmpl.yml`, `docker-caddy.env`, `secrets/homelab.env` | stack, Caddy and runner deploys | never committed; names in each stack's `.env.example` / `tmpl.yml.example` |

## Exit codes

Every check uses one convention, so "could not look" is never read as
"something is wrong" or "all is well":

| Code | Meaning |
|------|---------|
| 0 | clean: checked, nothing differs |
| 1 | drift or failure found (the report says what) |
| 2 | could not check (host unreachable, tool missing, unreadable file): result unknown |
| 75 | busy, try later: a backup run holds the lock (`restore-app-data.sh`, `deploy-backup-runner.sh`, `deploy-burndev-jobs.sh`), another operation holds the k3s maintenance lease (`deploy-k8s.sh`, `k3s_maintenance.py lease-acquire`), or another Caddy pair deploy runs (`deploy-caddy.sh --apply`) |

Follow it: `check-caddy-drift.sh`, `check-backup-runner-drift.sh`,
`check-k8s-drift.sh`, `check-policy.py` (2 = no
Docker), `audit/compare.py` (via `make audit`), `restore-app-data.sh` (2 = usage
error). The nightly `homelab-health-check.sh` publishes each check's code as
`homelab_check_exit_code{check=...}`; its checks are `stacks caddy k8s
backup-runner backup-freshness ha-backup inventory validate`.

## Commands: what they read and change

"Check" commands change nothing anywhere. Deploys change live hosts; run the
check form first and read its diff.

| Command | Reads | Changes | Check form |
|---------|-------|---------|------------|
| `make validate` | the repo | nothing | — |
| `scripts/deploy-burndev-jobs.sh --apply` (sudo) | a committed revision (`git archive`) | `/opt/homelab/releases/<sha>`, `/opt/homelab/current`, `/etc/cron.d/homelab-{backup-metrics,burndev-config}` | no flag (plan), `--check` |
| `make validate-container` | the repo (mounted read-only) | builds the `homelab-test:local` image | — |
| `bash scripts/deploy-k8s.sh` | `iac/kubernetes/`, the k3s API | the cluster; holds the lease `kube-system/homelab-maintenance`; refuses (75) while another operation holds it, and while a backup's marks are pending | `check-k8s-drift.sh` |
| `backup-app-data.sh --k3s-recover` (on the runner) | the k3s API | restores workloads a backup left scaled down/suspended | `k3s_maintenance.py ... pending` |
| `make integration-test` | the repo | a throwaway privileged k3s container | — |
| `make k8s-validate-live` | `iac/kubernetes`, the k3s API (discovery only) | nothing (`--dry-run=client`) | — |
| `make app-backup-check [VMID=114]` | app-data status and latest snapshot manifest on the NAS | nothing | [Check failures](runbook.md#diagnose-an-app-data-backup) |
| `make inventory-lint` | `inventory/hosts.yml`, `inventory/backup.yml` | nothing | — |
| `make audit` | every host over SSH, the k3s API (read-only) | writes `audit/<date>/raw/`, `audit/latest-drift.md` (gitignored) | — |
| `make status` | latest nightly metrics on burndev | nothing | 0 clean, 1 findings, 2 incomplete or stale (script exit codes) |
| `make check CHECK=k8s` | one check from the [troubleshooting table](../README.md) | local logs and check evidence | printed rc |
| `make stacks-check [HOST=h]` | one or all stack hosts | nothing (Ansible `--check --diff`) | — |
| `make deploy-stacks HOST=h [STACK=a,b]` | repo stack dir, `~/.secrets/docker-<stack>.env`, `.tmpl.yml`, `.files/` | that host's stack files; `up -d`, then restarts the services that declare a changed file (`x-homelab-on-change`); refuses undeclared files; on failure restores and verifies the old files | `make stacks-check` (all hosts) |
| `make stack-recover HOST=h STACK=s` | `/var/tmp/compose-<s>.deploy/` on the host | restores the files a failed deploy could not verifiably roll back, verifies them and the stack, drops the lock | `make stacks-check` |
| `bash scripts/deploy-caddy.sh [--apply] [--node N]` | `config/caddy/`, `docker-caddy.env`, `inventory/hosts.yml` (pair addresses, keepalived router_id/priority) | without `--apply`: nothing. With it: holds the pair lock (75 when busy), files on the backup node then the master, reloads only what changed | the same command without `--apply` |
| `bash scripts/deploy-backup-runner.sh [--rev R]` | `scripts/`, `inventory/hosts.yml`, `inventory/backup.yml` at a commit (`git archive`) | `/opt/homelab/releases/<sha>`, `/opt/homelab/current` and root's cron entries (backup, monthly restore drill) on the runner LXC (`backup.runner`); refuses (exit 75) while a backup runs | `check-backup-runner-drift.sh` |
| `make ansible-proxmox-update` / `-nodes-update` | inventory | apt upgrades on guests / rolling node upgrade **with reboots** | the `-check` targets |
| `make ansible-proxmox-vzdump` | inventory | `/etc/vzdump.conf` on the nodes | `-vzdump-check` |
| `make ansible-rsyslog` | inventory, NAS path prepared by hand | rsyslog config and rotation on CT 115; **restarts rsyslog** (UDP sent meanwhile is lost) | `-check` |
| `make ansible-rsyslog-forwarder` | inventory | burndev's rsyslog forward config (old `60-forward.conf`, `65-forward-loki.conf` renamed to `*.replaced`); restarts rsyslog | `-check` (asks for sudo) |
| `restore-app-data.sh restore ... [--apply]` | NAS recovery points | without `--apply`: nothing. With it: a `.restored-<ts>` copy beside the original, ownership applied and checked; never the live path or inside it | `restore-app-data.sh verify` |
| `restore-app-data.sh drill [POINT] [--target T]` | NAS recovery points | scratch space under `/var/tmp/homelab-restore-drill` (removed after), `backups/homelab/restore-drill.json`; no service host | `homelab_restore_test_*` |
| `bash scripts/sync-synology.sh` | the repo, **including `secrets/` and `.git`** | mirrors to the NAS with `--delete` | — |

## Who owns which fact

Edit the source; everything else is generated or deployed from it. Live state
wins when it disagrees: record it (`make audit` shows the differences), do not
hide it.

| Fact | Edit | Generated / consumed by | Deployed by | Drift check |
|------|------|-------------------------|-------------|-------------|
| Hosts, guests, IPs, nodes, roles, logins (`ssh_user`), stacks, backup sources, keepalived roles | `inventory/hosts.yml` | Ansible inventory (`homelab.py`), the backup plan (`backup_plan.py`), Caddy pair addresses and keepalived settings, runner location | — | `make audit`, `make validate` (semantic rules in `scripts/inventory_policy.py`) |
| Services, network, storage records | `inventory/{services,network,storage}.yml` | `network.yml public_hosts` is checked against the Caddyfile | — | `make validate` (`edge`, inventory rules) |
| Backup runner settings | `inventory/backup.yml` | the backup plan (`backup_plan.py`; nothing generated) | `deploy-backup-runner.sh` | `check-backup-runner-drift.sh` |
| Compose stacks | `iac/docker/<host>/<stack>/` (`_shared/` for all hosts) | — | `make deploy-stacks` | `make stacks-check` |
| Stack secrets | `~/.secrets/docker-<stack>.env` / `.tmpl.yml` on burndev | names listed in `.env.example` / `tmpl.yml.example` (policy rule `env`) | `make deploy-stacks` | `make stacks-check` |
| Edge Caddy + keepalived | `config/caddy/` (`keepalived.conf.tmpl`; per-node values in `inventory/hosts.yml`) | — | `deploy-caddy.sh` | `check-caddy-drift.sh` |
| k3s apps | `iac/kubernetes/` | — | `deploy-k8s.sh` | `check-k8s-drift.sh` |
| Policy exceptions | `iac/docker/policy.yml` (each with a reason) | `check-policy.py`, `validate-inventory.py` | — | `make validate` |
| Alert rules, dashboards | `iac/docker/kwsdisplay/monitoring/` | — | `make deploy-stacks HOST=kwsdisplay STACK=monitoring` | `make rules-test`, `make stacks-check` |
| burndev cron | `iac/backup/*.cron` | — | by hand (see each file's header): root files copied to `/etc/cron.d/`, `crontab iac/backup/burndev-user.cron` | compare `/etc/cron.d/` and `crontab -l` with the repo |

## Scheduled jobs

| When | Where | What |
|------|-------|------|
| every 5 min | burndev root cron (from `/opt/homelab/current`) | `backup-metrics.sh` → node-exporter textfile |
| 04:00 | runner LXC (`backup.runner`) | `backup-app-data.sh` (pauses OpenBao, stops other sources, copies, restarts) |
| 04:30 | burndev root cron (from `/opt/homelab/current`) | `backup-burndev-config.sh`, incl. the encrypted secrets copy (`backup-secrets.sh`) |
| 3rd of the month, 05:30 | runner LXC (`backup.runner`) | `restore-app-data.sh drill`: one sampled target restored to local scratch space and checked; result in `homelab_restore_test_*` |
| 05:30 | burndev user cron | `homelab-health-check.sh` (read-only) |
| vzdump schedule | Proxmox cluster jobs | guest images (`make backup-check` for freshness) |

Root jobs never run from `~/dev/homelab`: `scripts/deploy-burndev-jobs.sh
--apply` (with sudo) installs a committed revision as a root-owned, read-only
release in `/opt/homelab/releases/<sha>` and the cron files from it. Editing
or switching branches in the checkout changes nothing root runs until the next
`--apply`; `--check` (no sudo) shows whether the installed release matches.
The user crontab (health check) runs as npburney and stays in the checkout.

Logs: `/var/log/homelab/*.log` (root jobs), `~/.local/state/homelab/` (health
check), `/var/log/backup-app-data.log` on the runner.

## Rollback by deploy type

| Deploy | Automatic | By hand |
|--------|-----------|---------|
| Compose stack | any failure after the stack's lock restores the previous files from `/var/tmp/compose-<stack>.deploy/`, verifies them (sha256) and the stack's health; the lock is dropped only when that is verified | `git revert` the change, `make deploy-stacks HOST=h STACK=s`; unverified: `make stack-recover HOST=h STACK=s` |
| Caddy pair | a node that fails an install, activation or its health check is restored from `/root/caddy-rollback-<ts>/`, the restore is verified, and the run stops before its peer | copy `/root/caddy-rollback-<ts>/files/<name>` back to the path in its `MANIFEST`, `systemctl daemon-reload`, restart caddy and keepalived |
| burndev root jobs | — | `sudo bash scripts/deploy-burndev-jobs.sh --apply --rev "$(cat /opt/homelab/previous)"`; every older release stays in `/opt/homelab/releases/` |
| Backup runner | — | `bash scripts/deploy-backup-runner.sh --rev <sha>` with the sha from `/opt/homelab/previous` on the runner; older releases stay in `/opt/homelab/releases/` |
| k3s manifests | — | `git revert`, `deploy-k8s.sh` |
| App data | — | `restore-app-data.sh` (runbook "Restore app data from a recovery point") |
| OpenBao (any restart) | — | it comes back **sealed**: unseal with 2 of 3 keys (runbook "OpenBao after a restart"). Autoheal never restarts it (`policy.yml autoheal_never`) |
