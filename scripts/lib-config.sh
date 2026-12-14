#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# lib-config.sh — read config/hosts.yaml for every deploy/backup script.
#
# Requires: python3 with PyYAML (Debian: apt install python3-yaml). Without it
# every getter fails with that message: there is no text-based fallback, since
# a wrong host or IP is worse than no answer.
#
# Usage (after sourcing):
#   cfg_guests            # "vmid node name ip type enabled role stack" lines
#   cfg_guest_stack VMID  # stack string for a guest ("" if none)
#   cfg_guest_by_name NAME # line for the first guest matching NAME
#   cfg_nodes             # "name ip ssh_user" lines
#   cfg_nas               # "host ip share" + mount paths via cfg_nas_mount HOST
#   cfg_k3s               # "server nodes..." + kubeconfig via cfg_k3s_kubeconfig
#   cfg_backup            # "runner ssh_key runner_uid schedule"
#   cfg_guest_named NAME  # "vmid node ip" of the one guest with that name
#   cfg_guests_role ROLE  # "vmid node ip" per guest with that role
#
# All getters exit 1 (with a message on stderr) if hosts.yaml is missing or
# PyYAML is not installed.
# ─────────────────────────────────────────────────────────────────────────────

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOSTS_YAML="${HOSTS_YAML:-$REPO_DIR/config/hosts.yaml}"

_cfg_die() { echo "lib-config: $*" >&2; return 1; }

_cfg_require_file() {
  [ -f "$HOSTS_YAML" ] || _cfg_die "config/hosts.yaml not found at $HOSTS_YAML (copy from hosts.yaml.example if this is a fresh clone)"
}

# YAML -> bash via python3 + PyYAML (one call per query).
_cfg_py() {
  _cfg_require_file || return 1
  python3 - "$HOSTS_YAML" "$@" <<'PYEOF'
import sys, os

try:
    import yaml
except ImportError:
    sys.exit("lib-config: python3 PyYAML is required to read config/hosts.yaml "
             "(Debian: apt install python3-yaml)")

def load():
    with open(sys.argv[1]) as f:
        return yaml.safe_load(f) or {}

query = sys.argv[2]
d = load()

def emit_guests(d):
    for g in d.get("guests", []):
        if not g.get("enabled", True):
            continue
        print(f"{g['vmid']} {g['node']} {g['name']} {g.get('ip','')} {g.get('type','lxc')} {g.get('role','')} {g.get('stack','')}")

def emit_all_guests(d):
    for g in d.get("guests", []):
        print(f"{g['vmid']} {g['node']} {g['name']} {g.get('ip','')} {g.get('type','lxc')} {g.get('enabled',True)} {g.get('role','')} {g.get('stack','')}")

def emit_nodes(d):
    for n in d.get("proxmox_nodes", []):
        print(f"{n['name']} {n['ip']} {n.get('ssh_user','root')}")

def emit_standalone(d):
    for s in d.get("standalone", []):
        print(f"{s['name']} {s.get('ip','')} {s.get('role','')} {s.get('ssh_user','')} {s.get('stacks','')}")

def emit_nas(d):
    n = d.get("nas", {})
    print(f"{n.get('host','synology')} {n.get('ip','')} {n.get('share','')}")

def emit_nas_mount(d):
    n = d.get("nas", {})
    mp = n.get("mount_paths", {})
    # called with second arg = host key
    print(mp.get(sys.argv[3] if len(sys.argv) > 3 else "pve", ""))

def emit_k3s(d):
    k = d.get("k3s", {})
    print(f"{k.get('server','')} {' '.join(k.get('nodes',[]))} {k.get('kubeconfig','/etc/rancher/k3s/k3s.yaml')} {k.get('storage_class','local-path')}")

def emit_backup(d):
    b = d.get("backup", {})
    print(f"{b.get('runner','')} {b.get('ssh_key','')} {b.get('runner_uid','')} {b.get('schedule','')}")

def emit_guests_backup(d):
    # one line per guest with backup fields:
    # blabel ip btype bjump pause sources (pause: comma-joined sources, or -)
    for g in d.get("guests", []):
        if not g.get("enabled", True):
            continue
        blabel = g.get("blabel", g.get("name", ""))
        if not blabel:
            continue
        print(f"{blabel} {g.get('ip','')} {g.get('btype','')} {g.get('bjump','-')} {g.get('bpause') or '-'} {g.get('sources','')}")

def emit_pg_targets(d):
    for t in d.get("pg_targets", []):
        print(f"{t['blabel']} {t['ip']} {t['container']} {t['user']} {t['scope']} {t.get('database') or '-'}")

def emit_backup_targets(d):
    if "backup_targets" not in d:
        sys.exit(4)  # stale manifest: re-render
    for t in d["backup_targets"]:
        print(t)

def emit_standalone_backup(d):
    for s in d.get("standalone", []):
        blabel = s.get("blabel", s.get("name", ""))
        if not blabel:
            continue
        if not s.get("sources"):
            continue
        print(f"{blabel} {s.get('ip','')} {s.get('ssh_user','npburney')} {s.get('btype','native')} {s.get('bjump','-')} {s.get('sources','')}")

def emit_guest_named(d):
    # "vmid node ip" of the one enabled guest called argv[3]; exit 5 if none
    # or several (names are not unique: both Caddy LXCs are "caddy")
    hits = [g for g in d.get("guests", []) if g.get("enabled", True) and g.get("name") == sys.argv[3]]
    if len(hits) != 1:
        sys.exit(5)
    g = hits[0]
    print(f"{g['vmid']} {g['node']} {g.get('ip','')}")

def emit_guests_role(d):
    # "vmid node ip" per enabled guest with role argv[3], by vmid
    for g in sorted(d.get("guests", []), key=lambda g: g["vmid"]):
        if g.get("enabled", True) and g.get("role") == sys.argv[3]:
            print(f"{g['vmid']} {g['node']} {g.get('ip','')}")

funcs = {
    "guest-named": emit_guest_named,
    "guests-role": emit_guests_role,
    "guests": emit_guests,
    "guests-all": emit_all_guests,
    "guests-backup": emit_guests_backup,
    "pg-targets": emit_pg_targets,
    "backup-targets": emit_backup_targets,
    "standalone-backup": emit_standalone_backup,
    "nodes": emit_nodes,
    "standalone": emit_standalone,
    "nas": emit_nas,
    "nas-mount": emit_nas_mount,
    "k3s": emit_k3s,
    "backup": emit_backup,
}

if query in funcs:
    funcs[query](d)
else:
    sys.exit(2)
PYEOF
}

# ── Public getters ───────────────────────────────────────────────────────────

# cfg_guests: enabled guests, one per line: vmid node name ip type role stack
cfg_guests() {
  local out
  out="$(_cfg_py guests)" || { _cfg_die "cannot read guests"; return 1; }
  [ -n "$out" ] || { _cfg_die "no enabled guests in hosts.yaml"; return 1; }
  echo "$out"
}

# cfg_guests_all: all guests incl. disabled (with enabled flag)
cfg_guests_all() { _cfg_py guests-all || _cfg_die "cannot read guests"; }

# cfg_guest_by_name NAME -> line for first match
cfg_guest_by_name() {
  local name="$1" g
  while read -r g; do
    if [ "$(echo "$g" | awk '{print $3}')" = "$name" ]; then
      echo "$g"
      return 0
    fi
  done < <(cfg_guests)
  return 1
}

# cfg_guest_stack VMID -> stack string ("" if none)
cfg_guest_stack() {
  local vmid="$1" g
  while read -r g; do
    [ "$(echo "$g" | awk '{print $1}')" = "$vmid" ] && { echo "$g" | awk '{ $1=$2=$3=$4=$5=$6=""; print }' | sed 's/^ *//'; return 0; }
  done < <(cfg_guests)
  return 1
}

# cfg_nodes: proxmox nodes, one per line: name ip ssh_user
cfg_nodes() { _cfg_py nodes || _cfg_die "cannot read proxmox_nodes"; }

# cfg_nas: "host ip share"
cfg_nas() { _cfg_py nas; }

# cfg_nas_mount HOSTKEY -> mount path (defaults to "pve" key)
cfg_nas_mount() { _cfg_py nas-mount "$1"; }

# cfg_k3s: "server node1 node2 ... kubeconfig storageclass"
cfg_k3s() { _cfg_py k3s; }

# cfg_backup: "runner ssh_key runner_uid schedule"
cfg_backup() { _cfg_py backup; }

# cfg_guest_named NAME: "vmid node ip" of the one enabled guest with that name
cfg_guest_named() { _cfg_py guest-named "$1" || _cfg_die "no single enabled guest named '$1' in $HOSTS_YAML"; }

# cfg_guests_role ROLE: "vmid node ip" per enabled guest with that role
cfg_guests_role() { _cfg_py guests-role "$1" || _cfg_die "cannot read guests"; }

# Backup getters are strict: a reader failure is returned to the caller (no
# `|| true`), and an empty list is a valid answer. The backup runner compares
# what it parsed with cfg_backup_targets.

# cfg_guests_backup: enabled guests with backup fields, one per line:
#   blabel ip btype bjump pause sources   (pause: comma-joined, or "-")
cfg_guests_backup() { _cfg_py guests-backup || _cfg_die "cannot read guests (exit $?)"; }

# cfg_guests_strict: like cfg_guests, but an empty list is a valid answer
cfg_guests_strict() { _cfg_py guests || _cfg_die "cannot read guests (exit $?)"; }

# cfg_pg_targets: postgres dump targets, one per line:
#   blabel ip container user scope database("-" for cluster scope)
cfg_pg_targets() { _cfg_py pg-targets || _cfg_die "cannot read pg_targets (exit $?)"; }

# cfg_standalone_backup: standalone hosts with backup fields, one per line:
#   blabel ip ssh_user btype bjump sources
cfg_standalone_backup() { _cfg_py standalone-backup || _cfg_die "cannot read standalone hosts (exit $?)"; }

# cfg_backup_targets: the target list rendered from the inventory
cfg_backup_targets() { _cfg_py backup-targets || _cfg_die "no backup_targets in $HOSTS_YAML (exit $?): run make render"; }
