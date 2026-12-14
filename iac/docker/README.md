# Compose stacks

`<host>/<stack>/` holds one stack exactly as deployed on that host:

- `compose.yaml` — the compose file
- `live-path` — absolute path of the compose file on the host
- `.env.example` — key names of the `.env` (values: `~/.secrets/docker-<stack>.env`)
- other files — copied next to the compose file; `*.j2` files are templated
  with `stack_secrets` from `~/.secrets/docker-<stack>.tmpl.env`

`<host>` is the guest name (LXCs) or host id from `inventory/hosts.yml`, and the
host's `stacks:` list there decides what is deployed. `_shared/<stack>/` is
used by any host that lists the stack and has no own copy (autoheal).

`policy.yml` records image-provided healthchecks and justified exemptions for
`scripts/check-policy.py`.

See `docs/howto-add.md` to add a stack.
