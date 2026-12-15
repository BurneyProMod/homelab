#!/usr/bin/env bash
# Encrypted copy of burndev's secrets: bash scripts/backup-secrets.sh DEST_DIR
# Called by backup-burndev-config.sh (root cron); a failure fails that job, so
# the existing burndev-config backup alerts cover it.
#
# Writes DEST_DIR/secrets-<UTC time>.tar.gpg, encrypted to the OpenPGP public
# key in SECRETS_BACKUP_KEY (default /etc/homelab/secrets-backup.asc). The
# private key is never on burndev. Plaintext goes only through a pipe.
# Keeps the newest SECRETS_BACKUP_KEEP (30) copies, pruned only after a new one
# is complete. Setup and restore: docs/runbook.md, "Secrets backup".
#
# Exit 0: written, or no key was ever installed (says NOT CONFIGURED).
# Exit 1: failed; earlier copies are untouched.
set -euo pipefail

dest="${1:?usage: backup-secrets.sh DEST_DIR}"
key="${SECRETS_BACKUP_KEY:-/etc/homelab/secrets-backup.asc}"
home="${SECRETS_BACKUP_HOME:-/home/npburney}"
keep="${SECRETS_BACKUP_KEEP:-30}"

die() { echo "secrets backup: ERROR: $*" >&2; exit 1; }

if [ ! -e "$key" ]; then
  if compgen -G "$dest/secrets-*.tar.gpg" >/dev/null; then
    die "public key $key is gone but earlier copies exist"
  fi
  echo "secrets backup: NOT CONFIGURED (no $key); secrets are not being backed up"
  exit 0
fi
# Whoever can change the key decides who can read the next copy.
[ "$(stat -c %u "$key")" = "$(id -u)" ] || die "$key is not owned by the user running the backup"
[ -z "$(find "$key" -perm /022)" ] || die "$key is writable by group or others"

# Relative to $home. The last one only exists once k3s secrets have been written.
sources=(.secrets dev/homelab/secrets/homelab.env)
[ -e "$home/dev/homelab/iac/kubernetes/secrets.yaml" ] && sources+=(dev/homelab/iac/kubernetes/secrets.yaml)
for s in "${sources[@]}"; do
  [ -e "$home/$s" ] || die "missing source $home/$s"
  links="$(cd "$home" && find "$s" -type l)" || die "cannot read $home/$s"
  [ -z "$links" ] || die "symlink would be saved without its content: $(head -1 <<< "$links")"
done

umask 077
mkdir -p "$dest"
out="$dest/secrets-$(date -u +%Y%m%dT%H%M%SZ).tar.gpg"
gnupg="$(mktemp -d)"
trap 'rm -rf -- "$gnupg" "$out.partial"' EXIT

tar -C "$home" -cf - "${sources[@]}" |
  gpg --homedir "$gnupg" --batch --quiet --trust-model always \
      --recipient-file "$key" --encrypt --output "$out.partial" ||
  die "archive or encryption failed"
[ -s "$out.partial" ] || die "empty output"
mv "$out.partial" "$out"

find "$dest" -maxdepth 1 -name 'secrets-*.tar.gpg' | sort -r | tail -n +$((keep + 1)) |
  while read -r old; do rm -f -- "$old"; done
echo "secrets backup: wrote $out"
