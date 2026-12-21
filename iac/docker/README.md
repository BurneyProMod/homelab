# Compose stacks

`<host>/<stack>/` holds one stack exactly as deployed on that host:

- `compose.yaml` — the compose file
- `live-path` — absolute path of the compose file on the host
- `.env.example` — key names of the `.env` (values: `~/.secrets/docker-<stack>.env`)
- other files — copied next to the compose file (subdirectories are created);
  `*.j2` files are templated with `stack_secrets` from
  `~/.secrets/docker-<stack>.tmpl.yml`: a YAML mapping, `NAME: "value"`, every
  value a quoted string (example: `tmpl.yml.example`). This is not the `.env`
  format above, which Compose reads itself

Secret files, such as a compose `secrets:` file (e.g. monitoring's
`grafana-admin-pass.txt`), go in `~/.secrets/docker-<stack>.files/` under the
same relative path. They are installed mode 0600 and never shown in diffs.
Without that directory, nothing changes for the stack.

`<host>` is the guest name (LXCs) or host id from `inventory/hosts.yml`, and the
host's `stacks:` list there decides what is deployed. `_shared/<stack>/` is
used by any host that lists the stack and has no own copy (autoheal).

## Layout on a Docker VM

Each stack has one folder, `/opt/docker/<stack>/`:

- `compose.yaml` and `.env` (0600), both written by the deploy
- config and data in subfolders, with the names the stack already uses, bound
  as `./<name>`. Databases may use named volumes instead; they stay in Docker's
  default location. Docker runs with its default daemon settings

Exceptions:

- VM 125: recovery points from before 2026-12-21 hold its stacks under
  their old folder, `docker/home_npburney_docker_<stack>/`
- stash: its library is the NAS mount `/srv/stash` (docs/runbook.md)
- LXCs, burndev and kwsdisplay keep their paths (`live-path`)

`policy.yml` records image-provided healthchecks and justified exemptions for
`scripts/check-policy.py`.

See `docs/howto-add.md` to add a stack.
