#!/usr/bin/env bash
# scripts/edge_policy.py: network.yml public_hosts records every Caddy site
# with its upstream and auth; scripts/compose_policy.py literal_credentials,
# docker_socket_violations and autoheal_violations.

edge() { # runs edge_violations on $SANDBOX/Caddyfile and $SANDBOX/net.yml
  RC=0
  python3 - > "$SANDBOX/p.log" 2>&1 <<EOF || RC=$?
import sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from edge_policy import caddy_sites, edge_violations
S = '$SANDBOX'
print('\n'.join(edge_violations(caddy_sites(open(S + '/Caddyfile').read()),
                                yaml.safe_load(open(S + '/net.yml'))['public_hosts'])))
EOF
}

write_caddy() {
  cat > "$SANDBOX/Caddyfile" <<'EOF'
(proxy_lan) {
	@allowed remote_ip 192.168.1.0/24
	handle @allowed {
		reverse_proxy {args[0]}
	}
}
a.example.net {
	import proxy_lan 10.0.0.1:80
}
b.example.net {
	@allowed remote_ip 192.168.1.0/24
	handle @allowed {
		import forward_auth 10.0.0.2:3000
	}
}
c.example.net {
	@allowed remote_ip 192.168.1.0/24
	handle @allowed {
		route {
			reverse_proxy /outpost.goauthentik.io/* http://10.0.0.66:9000
			forward_auth http://10.0.0.66:9000 {
				uri /outpost.goauthentik.io/auth/caddy
			}
			basic_auth {
				u {$HASH}
			}
			reverse_proxy 10.31.0.2:43121
		}
	}
}
EOF
}

write_net() {
  cat > "$SANDBOX/net.yml" <<'EOF'
public_hosts:
  - {host: a.example.net, upstream: "10.0.0.1:80", edge_auth: [], app_auth: [none]}
  - {host: b.example.net, upstream: "10.0.0.2:3000", edge_auth: [forward-auth], app_auth: [unknown]}
  - {host: c.example.net, upstream: "10.31.0.2:43121", edge_auth: [forward-auth, basic], app_auth: [unknown]}
EOF
}

test_matching_inventory_passes() {
  write_caddy; write_net
  edge
  assert_eq "$RC" 0
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_drift_between_caddy_and_inventory_is_reported() {
  write_caddy; write_net
  # Inventory claims forward auth Caddy does not do (the old network.yml
  # error), names a wrong upstream, lists a site Caddy no longer serves and
  # omits app_auth; Caddy gains an ungated site.
  sed -i 's/a.example.net, upstream: "10.0.0.1:80", edge_auth: \[\]/a.example.net, upstream: "10.0.0.1:80", edge_auth: [forward-auth]/' "$SANDBOX/net.yml"
  sed -i 's/"10.0.0.2:3000"/"10.0.0.9:3000"/; s/, app_auth: \[unknown\]}$/}/' "$SANDBOX/net.yml"
  echo '  - {host: gone.example.net, upstream: "x", edge_auth: [], app_auth: [none]}' >> "$SANDBOX/net.yml"
  printf 'd.example.net {\n\treverse_proxy 10.0.0.4:80\n}\n' >> "$SANDBOX/Caddyfile"
  edge
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/p.log" "a.example.net: edge_auth ['forward-auth'] in network.yml, Caddy enforces []"
  assert_file_contains "$SANDBOX/p.log" "b.example.net: upstream '10.0.0.9:3000' in network.yml, Caddy uses '10.0.0.2:3000'"
  assert_file_contains "$SANDBOX/p.log" "c.example.net: no app_auth recorded"
  assert_file_contains "$SANDBOX/p.log" "gone.example.net: in network.yml public_hosts but not served by Caddy"
  assert_file_contains "$SANDBOX/p.log" "d.example.net: served by Caddy but missing from network.yml public_hosts"
  echo '  - {host: d.example.net, upstream: "10.0.0.4:80", edge_auth: [], app_auth: [none]}' >> "$SANDBOX/net.yml"
  edge
  assert_file_contains "$SANDBOX/p.log" "d.example.net: not gated to LAN/WireGuard"
  sed -i 's/{host: d.example.net, /{host: d.example.net, access: public, /' "$SANDBOX/net.yml"
  edge
  assert_file_lacks "$SANDBOX/p.log" "d.example.net"
}

test_old_network_inventory_fails_new_one_passes() {
  # The pre-2026-12-13 file listed 9 of 34 sites under an unchecked `auth:`
  # key: a site without app_auth, and Caddy sites missing entirely.
  python3 - "$REPO_DIR/inventory/network.yml" "$SANDBOX/net.yml" <<'PY'
import sys, yaml
n = yaml.safe_load(open(sys.argv[1]))
hosts = n["public_hosts"]
for h in hosts:
    if h.get("host") == "grafana.burney.network":
        h.pop("app_auth", None)
n["public_hosts"] = [h for h in hosts if h.get("host") != "qbit.burney.network"]
yaml.safe_dump(n, open(sys.argv[2], "w"), sort_keys=False)
PY
  cp "$REPO_DIR/config/caddy/Caddyfile" "$SANDBOX/Caddyfile"
  edge
  assert_file_contains "$SANDBOX/p.log" "grafana.burney.network: no app_auth recorded"
  assert_file_contains "$SANDBOX/p.log" "qbit.burney.network: served by Caddy but missing"
  cp "$REPO_DIR/inventory/network.yml" "$SANDBOX/net.yml"
  edge
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

creds() { # compose file -> violations
  python3 - "$1" > "$SANDBOX/p.log" 2>&1 <<EOF
import sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import literal_credentials
print('\n'.join(literal_credentials(yaml.safe_load(open(sys.argv[1])))))
EOF
}

test_literal_credentials_are_flagged_references_are_not() {
  cat > "$SANDBOX/c.yaml" <<'EOF'
services:
  db:
    environment:
      POSTGRES_PASSWORD: not-a-real-value
      POSTGRES_USER: paperless
      DB_PASSWORD_FILE: /run/secrets/db
      APP_SECRET: ${APP_SECRET}
      EMPTY_TOKEN: ""
  app:
    environment:
      - API_KEY=abc123
      - SECRET_FROM_ENV
      - JWT_SECRET=${JWT_SECRET:?}
EOF
  creds "$SANDBOX/c.yaml"
  assert_file_contains "$SANDBOX/p.log" "db: POSTGRES_PASSWORD is a literal"
  assert_file_contains "$SANDBOX/p.log" "app: API_KEY is a literal"
  assert_eq "$(grep -c . "$SANDBOX/p.log")" 2
}

test_old_paperless_compose_fails_new_one_passes() {
  # Before 2026-12-13 the database password was written into the file.
  sed 's|POSTGRES_PASSWORD: \${PAPERLESS_DBPASSWORD:?[^}]*}|POSTGRES_PASSWORD: some-literal|' \
    "$REPO_DIR/iac/docker/paperless/paperless/compose.yaml" > "$SANDBOX/old.yaml"
  assert_file_contains "$SANDBOX/old.yaml" "POSTGRES_PASSWORD: some-literal"
  creds "$SANDBOX/old.yaml"
  assert_file_contains "$SANDBOX/p.log" "db: POSTGRES_PASSWORD is a literal"
  creds "$REPO_DIR/iac/docker/paperless/paperless/compose.yaml"
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

sock() { # compose file -> socket violations
  python3 - "$1" > "$SANDBOX/p.log" 2>&1 <<EOF2
import sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import docker_socket_violations
print('\n'.join(docker_socket_violations(yaml.safe_load(open(sys.argv[1])))))
EOF2
}

test_docker_socket_only_through_read_only_proxy() {
  cat > "$SANDBOX/c.yaml" <<'EOF2'
services:
  socket-proxy:
    volumes: [/var/run/docker.sock:/var/run/docker.sock:ro]
  homepage:
    volumes:
      - {type: bind, source: /run/user/1000/docker.sock, target: /var/run/docker.sock}
EOF2
  sock "$SANDBOX/c.yaml"
  assert_file_contains "$SANDBOX/p.log" "homepage: mounts /run/user/1000/docker.sock (go through a socket-proxy service)"
  assert_eq "$(grep -c . "$SANDBOX/p.log")" 1
  sed -i 's|docker.sock:ro]|docker.sock]|' "$SANDBOX/c.yaml"
  sock "$SANDBOX/c.yaml"
  assert_file_contains "$SANDBOX/p.log" "socket-proxy: mounts /var/run/docker.sock read-write"
}

test_old_autoheal_fails_new_one_passes() {
  # Before 2026-12-13 autoheal mounted the Docker socket itself.
  for f in _shared/autoheal kwsdisplay/autoheal; do
    python3 - "$REPO_DIR/iac/docker/$f/compose.yaml" "$SANDBOX/old.yaml" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
d["services"]["autoheal"]["volumes"] = ["/var/run/docker.sock:/var/run/docker.sock"]
yaml.safe_dump(d, open(sys.argv[2], "w"), sort_keys=False)
PY
    sock "$SANDBOX/old.yaml"
    assert_file_contains "$SANDBOX/p.log" "autoheal: mounts"
    sock "$REPO_DIR/iac/docker/$f/compose.yaml"
    assert_eq "$(cat "$SANDBOX/p.log")" ""
  done
}

heal() { # autoheal compose, other stack composes... -> autoheal violations
  python3 - "$@" > "$SANDBOX/p.log" 2>&1 <<EOF2
import sys, yaml
sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import autoheal_violations
load = lambda f: yaml.safe_load(open(f))
print('\n'.join(autoheal_violations(load(sys.argv[1]),
                                   {f: load(f) for f in sys.argv[2:]},
                                   {'openbao': 'restart seals it'})))
EOF2
}

test_autoheal_never_restarts_openbao() {
  cat > "$SANDBOX/bao.yaml" <<'EOF2'
services:
  openbao: {image: openbao/openbao:2.6.1}
  other: {image: x, labels: [autoheal=true]}
EOF2
  cat > "$SANDBOX/ah.yaml" <<'EOF2'
services:
  autoheal:
    image: willfarrell/autoheal:latest
    environment: [AUTOHEAL_CONTAINER_LABEL=all]
EOF2
  heal "$SANDBOX/ah.yaml" "$SANDBOX/bao.yaml"
  assert_file_contains "$SANDBOX/p.log" "/openbao: autoheal watches every container on this host (restart seals it)"
  # label mode, openbao unlabelled: fine
  sed -i 's/=all/=autoheal/' "$SANDBOX/ah.yaml"
  heal "$SANDBOX/ah.yaml" "$SANDBOX/bao.yaml"
  assert_eq "$(cat "$SANDBOX/p.log")" ""
  # label mode with openbao labelled: flagged
  sed -i 's|openbao: {image: openbao/openbao:2.6.1}|openbao: {image: o, labels: {autoheal: "true"}}|' "$SANDBOX/bao.yaml"
  heal "$SANDBOX/ah.yaml" "$SANDBOX/bao.yaml"
  assert_file_contains "$SANDBOX/p.log" "/openbao: labelled autoheal=true (restart seals it)"
  # unset label means willfarrell's default "autoheal", still label mode
  sed -i '/environment/d' "$SANDBOX/ah.yaml"
  heal "$SANDBOX/ah.yaml" "$SANDBOX/bao.yaml"
  assert_file_contains "$SANDBOX/p.log" "labelled autoheal=true"
}

test_identity_autoheal_leaves_openbao_out() {
  # the shared autoheal (what identity ran on 2026-12-14) restarts OpenBao
  heal "$REPO_DIR/iac/docker/_shared/autoheal/compose.yaml" "$REPO_DIR/iac/docker/identity/openbao/compose.yaml"
  assert_file_contains "$SANDBOX/p.log" "autoheal watches every container on this host"
  heal "$REPO_DIR/iac/docker/identity/autoheal/compose.yaml" \
       "$REPO_DIR/iac/docker/identity/openbao/compose.yaml" "$REPO_DIR/iac/docker/identity/lldap/compose.yaml"
  assert_eq "$(cat "$SANDBOX/p.log")" ""
  assert_file_contains "$REPO_DIR/iac/docker/identity/lldap/compose.yaml" 'autoheal: "true"'
}

envex() { # stack dir -> env example violations
  python3 - "$1" > "$SANDBOX/p.log" 2>&1 <<EOF2
import sys; from pathlib import Path
sys.path.insert(0, '$REPO_DIR/scripts')
from compose_policy import env_example_violations
print('\n'.join(env_example_violations(Path(sys.argv[1]))))
EOF2
}

test_env_examples_list_every_variable_without_values() {
  S="$SANDBOX/st"; mkdir -p "$S/conf"
  cat > "$S/compose.yaml" <<'EOF2'
services:
  app:
    image: x
    env_file: .env
    environment:
      DB_PASSWORD: ${DB_PASSWORD:?set it}
      VERSION: ${APP_VERSION:-1}
      LITERAL: $${NOT_A_VAR}
EOF2
  echo 'token: {{ stack_secrets.API_TOKEN }} {{ stack_secrets["OTHER"] }}' > "$S/conf/app.yml.j2"
  envex "$S"
  assert_file_contains "$SANDBOX/p.log" ".env.example missing (needs APP_VERSION, DB_PASSWORD)"
  assert_file_contains "$SANDBOX/p.log" "tmpl.yml.example missing (needs API_TOKEN, OTHER)"
  assert_file_lacks "$SANDBOX/p.log" "NOT_A_VAR"
  printf 'DB_PASSWORD=hunter2\n' > "$S/.env.example"
  printf 'API_TOKEN: "<token from the UI>"\nOTHER: ""\n' > "$S/tmpl.yml.example"
  envex "$S"
  assert_file_contains "$SANDBOX/p.log" ".env.example lacks APP_VERSION"
  assert_file_contains "$SANDBOX/p.log" ".env.example: DB_PASSWORD has a value"
  assert_eq "$(grep -c . "$SANDBOX/p.log")" 2
  printf 'DB_PASSWORD=\nAPP_VERSION=1.2\n' > "$S/.env.example"
  envex "$S"
  assert_eq "$(cat "$SANDBOX/p.log")" ""
}

test_template_example_must_be_what_the_deploy_accepts() {
  local S="$SANDBOX/stack" bad
  mkdir -p "$S"
  printf 'services: {}\n' > "$S/compose.yaml"
  printf '{{ stack_secrets.API_TOKEN }}\n' > "$S/conf.j2"
  for bad in 'API_TOKEN:' 'API_TOKEN: 5' 'API_TOKEN: yes' '- API_TOKEN' 'API_TOKEN: [""]' '1: ""' 'API_TOKEN: "' ''; do
    printf '%s\n' "$bad" > "$S/tmpl.yml.example"
    envex "$S"
    assert_file_contains "$SANDBOX/p.log" "tmpl.yml.example must be a YAML mapping"
  done
  printf 'API_TOKEN: ""\n' > "$S/tmpl.yml.example"
  envex "$S"
  assert_file_lacks "$SANDBOX/p.log" "tmpl.yml.example"
}

test_env_file_without_variables_still_needs_an_example() {
  S="$SANDBOX/st"; mkdir -p "$S"
  printf 'services:\n  app: {image: x, env_file: [.env]}\n' > "$S/compose.yaml"
  envex "$S"
  assert_file_contains "$SANDBOX/p.log" ".env.example missing (needs the env_file .env names)"
}

test_template_secret_stacks_have_examples() {
  for s in files/filebrowser kwsdisplay/monitoring; do
    envex "$REPO_DIR/iac/docker/$s"
    assert_eq "$(cat "$SANDBOX/p.log")" "" "$s:"
  done
  PYTHONPATH="$REPO_DIR/iac/ansible/roles/compose_stack/filter_plugins" python3 - "$REPO_DIR/iac/docker" <<'PYTEST'
from pathlib import Path
import sys
from compose_changes import compose_files

for example in Path(sys.argv[1]).glob("*/*/tmpl.yml.example"):
    files = compose_files(example.parent)
    assert any(f["kind"] == "template" for f in files), example
    assert not any(f["dest"] in {"tmpl.yml.example", ".env.example", "live-path"} for f in files), example
PYTEST
}

test_config_file_credentials() {
  # The SNMP exporter config carried a literal password until 2026-12-14.
  local S="$SANDBOX/stack"; mkdir -p "$S/snmp" "$S/grafana"
  printf 'auths:\n  v3:\n    username: u\n    password: Hunter2x\n' > "$S/snmp/snmp.yml"
  printf 'auths:\n  v3:\n    password: {{ stack_secrets.SNMP_PASSWORD }}\n' > "$S/snmp/ok.yml.j2"
  printf '[auth]\nclient_secret = ${GF_SECRET}\ntoken_url = https://idp/token\nadmin_password = s3cr3tvalue\n' > "$S/grafana/grafana.ini"
  printf 'password: example\n' > "$S/tmpl.yml.example"
  python3 -c "
import sys; sys.path.insert(0, '$REPO_DIR/scripts')
from pathlib import Path
from compose_policy import config_file_credentials
print('\n'.join(config_file_credentials(Path('$S'))))" > "$SANDBOX/c.log"
  assert_file_contains "$SANDBOX/c.log" "snmp/snmp.yml:4: password is a literal"
  assert_file_contains "$SANDBOX/c.log" "grafana/grafana.ini:4: admin_password is a literal"
  assert_eq "$(wc -l < "$SANDBOX/c.log")" 2 "$(cat "$SANDBOX/c.log")"
}
