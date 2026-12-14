#!/usr/bin/env bash
# Canonical NAS paths for the homelab repo. Source this file, then use the
# variables. Override NAS_ROOT per host (e.g. burndev mounts the same share at
# /mnt/syn) by exporting it before sourcing.

: "${NAS_ROOT:=/mnt/synology/homelab}"
REPO_MIRROR="$NAS_ROOT/repo"
# Old backup directories under $NAS_ROOT/backups/homelab/ were created with
# mixed ownership (some files owned by NFS server root) and the unprivileged
# LXC runner can no longer write into them. The "current" subdirectory is owned
# entirely by the runner, so backups can proceed without deleting the historical
# sets in the parent directory.
BACKUP_ROOT="$NAS_ROOT/backups/homelab/current"
