#!/usr/bin/env bash
# Integration test: roles/compose_stack against real Docker Compose (the
# local CLI, which must be the homelab's version, v5.8.1) and a throwaway
# Docker daemon (docker:29.10.2-dind). Checks what the offline fake
# (tests/fixtures/fake-docker.py) assumes about Compose:
#   - a config-only change restarts only the declared service and recreates
#     nothing, and the container then sees the new file (single-file bind);
#   - a .env change recreates the service and its network_mode child;
#   - depends_on restart: true carries a restart to the child, which keeps
#     its network; service-level x- fields do not recreate anything;
#   - a deploy that turns a service unhealthy is rolled back, verified, and
#     the container sees the old file again.
#
#   make integration-test        (needs Docker that can run a privileged
#                                 container, and network to pull images once)
#
# Nothing here touches the homelab: the daemon lives and dies in a container
# named homelab-compose-it-<pid>. Exit 0 all passed, 1 a check failed, 2 setup failed.
set -euo pipefail

cd "$(dirname "$0")/../.."
REPO_DIR="$PWD"
DIND="docker:29.10.2-dind@sha256:ff6bd2b68a433ad63bb88db1db2087d0e6d1a5a913b3ca42dfe3cb3bd6475881"
BUSYBOX="busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
NAME="homelab-compose-it-$$"
# Bind sources must exist at the same path inside the inner daemon, so the
# work directory is shared with it (not /tmp, which may be private).
mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}"
WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/homelab-compose-it.XXXXXX")"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

pass=0 failed=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { failed=$((failed + 1)); echo "FAIL $*"; }
check() { # description, then a command that must succeed
  local d="$1"; shift
  if "$@" > "$WORK/check.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/     /' "$WORK/check.out"; fi
}

echo "== Compose: $(docker compose version --short) (homelab: 5.8.1) =="
echo "== starting a throwaway Docker daemon ($DIND) =="
docker run -d --name "$NAME" --privileged -e DOCKER_TLS_CERTDIR= -v "$WORK:$WORK" \
  -p 127.0.0.1::2375 "$DIND" --host=tcp://0.0.0.0:2375 >/dev/null || exit 2
# Only what talks to the throwaway daemon gets its address; this shell's own
# docker (and the EXIT trap) keeps talking to the outer one.
INNER="tcp://$(docker port "$NAME" 2375/tcp | head -1)"
inner() { DOCKER_HOST="$INNER" docker "$@"; }
for _ in $(seq 1 60); do inner info >/dev/null 2>&1 && break; sleep 1; done
inner info >/dev/null 2>&1 || { echo "inner daemon did not start" >&2; exit 2; }
inner pull -q "$BUSYBOX" >/dev/null || exit 2

# The real role, through the same play the offline tests use.
SANDBOX="$WORK"
REPO="$WORK/repo/host1/it" LIVE="$WORK/live/it"
mkdir -p "$REPO/vpn" "$WORK/secrets" "$WORK/rb" "$WORK/live" "$WORK/tmp"
echo "$LIVE/compose.yaml" > "$REPO/live-path"
cat > "$REPO/compose.yaml" <<EOF
services:
  vpn:
    image: $BUSYBOX
    command: ["sleep", "100000"]
    environment: {TAG: "\${TAG:?}"}
    volumes: ["./vpn:/vpn:ro"]
    healthcheck: {test: ["CMD", "true"], interval: 1s, start_period: 1s}
    restart: unless-stopped
    x-homelab-on-change: {restart: [vpn/]}
  client:
    image: $BUSYBOX
    command: ["sleep", "100000"]
    network_mode: "service:vpn"
    depends_on: {vpn: {condition: service_healthy, restart: true}}
    restart: unless-stopped
  web:
    image: $BUSYBOX
    command: ["sleep", "100000"]
    volumes: ["./web.conf:/web.conf:ro"]
    healthcheck: {test: ["CMD", "grep", "-q", "good", "/web.conf"], interval: 1s, retries: 2, start_period: 1s}
    restart: unless-stopped
    x-homelab-on-change: {restart: [web.conf]}
x-homelab-no-restart: [README.md]
EOF
echo "good 1" > "$REPO/web.conf"
echo "v1" > "$REPO/vpn/vpn.conf"
echo "notes" > "$REPO/README.md"
echo "TAG=1" > "$WORK/secrets/docker-it.env"
local_ansible_cfg() { # as tests/lib.sh
  printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' "$(command -v python3)" > "$WORK/hosts.ini"
  printf '[defaults]\ninventory = %s\nroles_path = %s\ncollections_path = %s\nlocalhost_warning = False\n[inventory]\nunparsed_is_failed = True\n' \
    "$WORK/hosts.ini" "$REPO_DIR/iac/ansible/roles" "$REPO_DIR/iac/ansible/collections" > "$WORK/ansible.cfg"
}
local_ansible_cfg
play() {
  RC=0
  DOCKER_HOST="$INNER" ANSIBLE_CONFIG="$WORK/ansible.cfg" ANSIBLE_LOCAL_TEMP="$WORK/ansible-tmp" TEST_STACKS=it TMPDIR="$WORK/tmp" \
    SANDBOX="$SANDBOX" "$REPO_DIR/iac/ansible/.venv/bin/ansible-playbook" "$REPO_DIR/tests/ansible/compose-stack.yml" \
    -e compose_stack_verify_timeout=40 -e compose_stack_verify_delay=2 > "$WORK/play.log" 2>&1 || RC=$?
}
dc() { inner compose -f "$LIVE/compose.yaml" "$@"; }
cid() { dc ps -q "$1"; }
started() { inner inspect -f '{{.State.StartedAt}}' "$(cid "$1")"; }
snap() { for s in vpn client web; do printf '%s=%s@%s ' "$s" "$(cid $s)" "$(started $s)"; done; }
same() { [ "$1" = "$2" ] || { echo "expected: $1"; echo "got:      $2"; return 1; }; }
differ() { [ "$1" != "$2" ] || { echo "unchanged: $1"; return 1; }; }
rc_is() { [ "$RC" = "$1" ] || { echo "rc $RC, expected $1"; tail -25 "$WORK/play.log"; return 1; }; }
no_lock() { [ ! -e "$WORK/rb/compose-it.deploy" ] || { ls -la "$WORK/rb/compose-it.deploy"; return 1; }; }

echo "== first deploy =="
play
check "first deploy succeeds" rc_is 0
check "all services healthy" dc up -d --no-recreate --wait --wait-timeout 30
check "no lock left" no_lock

echo "== config-only change =="
s0="$(snap)"; v0="$(started vpn)"; w0="$(cid web)"
echo "good 2" > "$REPO/web.conf"
play
check "deploy succeeds" rc_is 0
check "web sees the new single-file bind" same "good 2" "$(dc exec -T web cat /web.conf)"
check "web restarted, not recreated" same "$w0" "$(cid web)"
check "vpn untouched" same "$v0" "$(started vpn)"
check "client untouched" same "$(echo "$s0" | grep -o 'client=[^ ]*')" "$(snap | grep -o 'client=[^ ]*')"
check "the plan named the restart" grep -q 'restart (x-homelab-on-change): web' "$WORK/play.log"

echo "== declarations only (x- fields) =="
s0="$(snap)"
sed -i 's/x-homelab-no-restart: \[README.md\]/x-homelab-no-restart: [README.md, NOTES.md]/' "$REPO/compose.yaml"
play
check "deploy succeeds" rc_is 0
check "no container recreated or restarted" same "$s0" "$(snap)"

echo "== .env change =="
v0="$(cid vpn)"; c0="$(cid client)"; w0="$(snap | grep -o 'web=[^ ]*')"
echo "TAG=2" > "$WORK/secrets/docker-it.env"
play
check "deploy succeeds" rc_is 0
check "vpn recreated" differ "$v0" "$(cid vpn)"
check "client (network_mode: service:vpn) recreated with it" differ "$c0" "$(cid client)"
check "web untouched" same "$w0" "$(snap | grep -o 'web=[^ ]*')"
check "the plan named the environment change" grep -q 'environment vpn' "$WORK/play.log"
check "the plan printed no value" bash -c "! grep -q 'TAG=2' '$WORK/play.log'"

echo "== vpn config change: restart carried to client by depends_on restart: true =="
v0="$(started vpn)"; c0="$(started client)"; ci="$(cid client)"
echo "v2" > "$REPO/vpn/vpn.conf"
play
check "deploy succeeds" rc_is 0
check "vpn restarted" differ "$v0" "$(started vpn)"
check "client restarted" differ "$c0" "$(started client)"
check "client not recreated" same "$ci" "$(cid client)"
check "client still has vpn's network" dc exec -T client sh -c 'ip -o addr | grep -q eth0'

echo "== a change that makes web unhealthy is rolled back =="
w0="$(cid web)"
echo "broken" > "$REPO/web.conf"
play
check "deploy fails" rc_is 2
check "rollback verified" grep -q 'rollback verified' "$WORK/play.log"
check "live file restored" same "good 2" "$(cat "$LIVE/web.conf")"
check "web sees the old file again" same "good 2" "$(dc exec -T web cat /web.conf)"
check "web healthy again" dc up -d --no-recreate --wait --wait-timeout 30 web
check "no lock left after a verified rollback" no_lock

echo "== undeclared file =="
echo "good 2" > "$REPO/web.conf"
echo "x" > "$REPO/extra.txt"
play
check "deploy refused" rc_is 2
check "it names the file" grep -q 'no service declares what to do when these change: extra.txt' "$WORK/play.log"
check "file not left live" test ! -e "$LIVE/extra.txt"

echo
echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ]
