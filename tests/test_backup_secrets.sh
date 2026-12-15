#!/usr/bin/env bash
# scripts/backup-secrets.sh with a throwaway key and dummy secrets only.

secrets_setup() {
  H="$SANDBOX/userhome" D="$SANDBOX/nas/secrets" OWNER_GPG="$SANDBOX/owner-gpg"
  mkdir -p "$H/.secrets/docker-x.files" "$H/dev/homelab/secrets" "$H/dev/homelab/iac/kubernetes" "$OWNER_GPG"
  chmod 700 "$OWNER_GPG"
  printf 'PASSWORD=dummy-value-1 $x "q"\n' > "$H/.secrets/docker-x.env"
  head -c 3000 /dev/urandom > "$H/.secrets/docker-x.files/blob.bin"
  printf 'TOKEN=dummy-value-2\n' > "$H/dev/homelab/secrets/homelab.env"
  chmod 600 "$H/.secrets/docker-x.env" "$H/dev/homelab/secrets/homelab.env"
  gpg --homedir "$OWNER_GPG" --batch --quiet --passphrase '' --quick-generate-key test-owner future-default default never 2>/dev/null
  KEY="$SANDBOX/key.asc"
  gpg --homedir "$OWNER_GPG" --batch --armor --export test-owner > "$KEY"
  chmod 644 "$KEY"
}

secrets_run() {
  RC=0
  SECRETS_BACKUP_KEY="$KEY" SECRETS_BACKUP_HOME="$H" SECRETS_BACKUP_KEEP="${KEEP:-30}" \
    bash "$REPO_DIR/scripts/backup-secrets.sh" "$D" > "$SANDBOX/s.log" 2>&1 || RC=$?
}

copies() { find "$D" -maxdepth 1 -name 'secrets-*' 2>/dev/null | wc -l; }
kill_agent() { gpgconf --homedir "$OWNER_GPG" --kill all 2>/dev/null || true; }

test_restore_gives_back_every_file_and_mode_and_nothing_is_plaintext() {
  secrets_setup
  secrets_run
  assert_eq "$RC" 0 "$(cat "$SANDBOX/s.log")"
  assert_eq "$(copies)" 1
  local f; f="$(find "$D" -name 'secrets-*.tar.gpg')"
  assert_eq "$(stat -c %a "$f")" 600
  ! grep -rq 'dummy-value' "$D" "$SANDBOX/s.log" || fail "plaintext in the backup or the log"
  mkdir "$SANDBOX/restored"
  gpg --homedir "$OWNER_GPG" --batch --quiet --decrypt "$f" | tar -x -C "$SANDBOX/restored"
  diff -r "$H/.secrets" "$SANDBOX/restored/.secrets" || fail ".secrets differs"
  cmp "$H/dev/homelab/secrets/homelab.env" "$SANDBOX/restored/dev/homelab/secrets/homelab.env"
  assert_eq "$(stat -c %a "$SANDBOX/restored/.secrets/docker-x.env")" 600
  kill_agent
}

test_a_machine_without_the_private_key_cannot_read_it() {
  secrets_setup
  secrets_run
  local other="$SANDBOX/other-gpg"; mkdir -m 700 "$other"
  ! gpg --homedir "$other" --batch --decrypt "$D"/secrets-*.tar.gpg >/dev/null 2>&1 || fail "decrypted without the key"
  kill_agent
}

test_without_a_key_it_says_so_and_after_a_copy_exists_it_fails() {
  secrets_setup
  mv "$KEY" "$KEY.away"
  secrets_run
  assert_eq "$RC" 0
  assert_file_contains "$SANDBOX/s.log" "NOT CONFIGURED"
  assert_eq "$(copies)" 0
  mv "$KEY.away" "$KEY"; secrets_run; mv "$KEY" "$KEY.away"
  secrets_run
  assert_eq "$RC" 1
  assert_file_contains "$SANDBOX/s.log" "is gone but earlier copies exist"
  kill_agent
}

test_failures_leave_earlier_copies_and_no_partial_file() {
  secrets_setup
  secrets_run
  local before; before="$(cd "$D" && sha256sum -- *)"
  chmod g+w "$KEY"; secrets_run
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/s.log" "writable by group or others"
  chmod 644 "$KEY"; echo "not a key" > "$SANDBOX/bad.asc"; chmod 644 "$SANDBOX/bad.asc"; KEY="$SANDBOX/bad.asc" secrets_run
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/s.log" "archive or encryption failed"
  KEY="$SANDBOX/key.asc"
  ln -s /etc/hostname "$H/.secrets/link"; secrets_run
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/s.log" "symlink would be saved without its content"
  rm "$H/.secrets/link"; mv "$H/dev/homelab/secrets/homelab.env" "$SANDBOX/moved"; secrets_run
  assert_eq "$RC" 1; assert_file_contains "$SANDBOX/s.log" "missing source"
  assert_eq "$(cd "$D" && sha256sum -- *)" "$before"
  kill_agent
}

test_retention_keeps_the_newest_copies() {
  secrets_setup
  mkdir -p "$D"
  touch "$D/secrets-20200101T000000Z.tar.gpg" "$D/secrets-20200102T000000Z.tar.gpg"
  KEEP=2 secrets_run
  assert_eq "$RC" 0 "$(cat "$SANDBOX/s.log")"
  assert_eq "$(copies)" 2
  [ ! -e "$D/secrets-20200101T000000Z.tar.gpg" ] || fail "oldest copy kept"
  [ -e "$D/secrets-20200102T000000Z.tar.gpg" ] || fail "second newest removed"
  kill_agent
}
