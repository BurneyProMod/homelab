#!/usr/bin/env python3
"""Mutation check: prove the tests reach the safeguards they claim to cover.

Each entry breaks one safeguard in a throwaway copy of the repo and names the
test files that must then fail. A mutation the tests do not notice
("SURVIVED") means a test passes without exercising that code path.

    python3 tests/mutations.py            all entries
    python3 tests/mutations.py NAME ...   only those

Exit 0 when every mutation was caught, 1 when one survived, 2 when an entry
no longer applies (its text is gone: update the entry with the code).
"""
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]

# name: (file, exact text to find (must occur once), replacement, test files)
MUTATIONS = {
    "backup-reader-drops-jumped-guests": (
        "scripts/backup-app-data.sh", "    IFS=$'\\t' read -r label ip type jump pause sources <<< \"$entry\"\n",
        "    IFS=$'\\t' read -r label ip type jump pause sources <<< \"$entry\"\n    [ \"$jump\" = - ] || continue\n",
        ["tests/test_backup_phase1.sh"]),
    "plan-prints-empty-fields": (
        "scripts/backup_plan.py", "        if empty is None:\n            raise PlanError(f\"{what} is empty\")\n        return empty",
        "        if empty is None:\n            raise PlanError(f\"{what} is empty\")\n        return \"\"",
        ["tests/test_backup_plan.sh"]),
    "plan-allows-whitespace-in-lists": (
        "scripts/backup_plan.py", "        if not s or any(c.isspace() for c in s):",
        "        if not s:", ["tests/test_backup_plan.sh"]),
    "plan-allows-duplicate-labels": (
        "scripts/backup_plan.py", "        if r[\"label\"] in seen:\n",
        "        if False:\n", ["tests/test_backup_plan.sh"]),
    "plan-includes-stopped-guests": (
        "scripts/backup_plan.py", "            if running:\n                guests.append(",
        "            if True:\n                guests.append(", ["tests/test_backup_plan.sh"]),
    "plan-space-separated": (
        "scripts/backup_plan.py", '    sys.stdout.write("".join("\\t".join(row) + "\\n" for row in plan[argv[1]]))',
        '    sys.stdout.write("".join(" ".join(row) + "\\n" for row in plan[argv[1]]))',
        ["tests/test_backup_plan.sh"]),
    "backup-ignores-plan-failure": (
        "scripts/backup-app-data.sh", '  if ! __out="$(python3 "$REPO_DIR/scripts/backup_plan.py" "$2")"; then',
        '  if ! __out="$(python3 "$REPO_DIR/scripts/backup_plan.py" "$2" || true)"; then',
        ["tests/test_backup_phase1.sh"]),
    "inventory-guesses-without-cluster": (
        "iac/ansible/inventory/homelab.py", "        if live is None:\n            raise ValueError(",
        "        if False:\n            raise ValueError(", ["tests/test_ansible_inventory.sh"]),
    "k3s-guests-by-name": (
        "iac/ansible/inventory/homelab.py", '            if guest.get("role") == "k3s":',
        '            if guest["name"].startswith("k3s-"):', ["tests/test_ansible_inventory.sh"]),
    "restore-inside-live-path": (
        "scripts/restore-app-data.sh",
        '    "${live%/}/"*) die "refusing to restore over or inside the live path $live; restore beside it and swap" ;;',
        '    "${live%/}/") die "refusing to restore over or inside the live path $live; restore beside it and swap" ;;',
        ["tests/test_restore.sh"]),
    "verify-skips-sqlite": (
        "scripts/restore_checks.py", '            if result == "ok":\n', '            if True:\n', ["tests/test_restore.sh"]),
    "drill-ignores-missing-paths": (
        "scripts/restore_checks.py", "    if missing:\n", "    if False:\n", ["tests/test_restore.sh"]),
    "drill-ignores-wrong-owner": (
        "scripts/restore_checks.py", "            wrong += (st.st_uid, st.st_gid) != (int(uid), int(gid))",
        "            wrong += 0", ["tests/test_restore.sh"]),
    "drill-forgets-last-success": (
        "scripts/restore_checks.py", '"last_success": now if ok else int(prev.get("last_success") or 0),',
        '"last_success": now if ok else 0,', ["tests/test_restore.sh"]),
    "compose-undeclared-change-accepted": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml",
        "            that: _changes.undeclared | length == 0",
        "            that: true", ["tests/test_compose_stack.sh"]),
    "compose-lock-ignored": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml",
        "        that: not _pre.results[2].stat.exists",
        "        that: true", ["tests/test_compose_stack.sh"]),
    "compose-unverified-rollback-releases-lock": (
        "iac/ansible/roles/compose_stack/tasks/restore.yml",
        '    _rollback_ok: "{{ _restore.rc == 3 or _bad | length == 0 }}"',
        '    _rollback_ok: "{{ true }}"', ["tests/test_compose_stack.sh"]),
    "compose-ps-failure-ignored": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml",
        "      failed_when: _ps_before.rc != 0 and _pre.results[1].stat.exists",
        "      failed_when: false", ["tests/test_compose_stack.sh"]),
    "compose-restart-skipped": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml",
        "              when: _changes.restart | length > 0\n",
        "              when: false\n", ["tests/test_compose_stack.sh"]),
    "stack-policy-undeclared-files": (
        "scripts/check-policy.py",
        '    for v in compose_restarts(doc, stack_files(compose.parent))["undeclared"]:',
        '    for v in []:', ["tests/test_stack_policy.sh"]),
    "k3s-restore-on-exit": (
        "scripts/backup-app-data.sh",
        '    k3s_finish || log "  WARN: k3s restore incomplete - run: bash scripts/backup-app-data.sh --k3s-recover"',
        "    true",
        ["tests/test_backup_app_data.sh", "tests/test_backup_phase1.sh"]),
    "caddy-rollback-on-activation-failure": (
        "scripts/lib/caddy-node.sh", '      log "FAIL: activation failed"; rollback\n',
        '      log "FAIL: activation failed"; exit 1\n', ["tests/test_deploy_caddy.sh"]),
    "caddy-rollback-on-install-failure": (
        "scripts/lib/caddy-node.sh", "    if ! install_changed; then rollback; fi",
        "    install_changed || exit 1", ["tests/test_deploy_caddy.sh"]),
    "caddy-rollback-unverified": (
        "scripts/lib/caddy-node.sh", '      cmp -s "$B/files/$name" "$R$dest" || bad+=("$dest not restored")',
        '      true', ["tests/test_deploy_caddy.sh"]),
    "caddy-node-lock": (
        "scripts/lib/caddy-node.sh", '  flock -n 9 || { log "another Caddy deploy is applying on this node"; exit 75; }',
        '  true', ["tests/test_deploy_caddy.sh"]),
    "caddy-pair-lock": (
        "scripts/deploy-caddy.sh", '  flock -n 8 || { echo "another Caddy pair deploy is running ($PAIR_LOCK)" >&2; exit 75; }',
        '  true', ["tests/test_deploy_caddy.sh"]),
    "alert-rule-shape": (
        "scripts/monitoring_policy.py",
        '            if a.get("instant") is not True or a.get("range") is not False:',
        '            if False:', ["tests/test_monitoring_policy.sh"]),
    "config-file-credentials": (
        "scripts/compose_policy.py", "            if m and not _CONFIG_SKIP.search(m.group(2))",
        "            if False and m and not _CONFIG_SKIP.search(m.group(2))", ["tests/test_edge_policy.sh"]),
    "compose-literal-credentials": (
        "scripts/compose_policy.py",
        '            out.append(f"{name}: {key} is a literal',
        '            continue\n            out.append(f"{name}: {key} is a literal', ["tests/test_edge_policy.sh"]),
    "runner-zero-test-files": (
        "tests/run.sh", '[ -n "$found" ] || { broken+=("$f: defines no test_ function"); continue; }',
        '[ -n "$found" ] || continue', ["tests/test_harness.sh"]),
    "burndev-jobs-unsafe-parent": (
        "scripts/lib/release.sh",
        "[ -z \"$bad\" ] || { printf 'ERROR: unsafe parent directories:\\n%s\\n' \"$bad\" >&2; return 1; }", 'true',
        ["tests/test_deploy_burndev_jobs.sh"]),
    "burndev-jobs-lock": (
        "scripts/deploy-burndev-jobs.sh", 'flock -n 9 || die', 'true || die',
        ["tests/test_deploy_burndev_jobs.sh"]),
    "runner-deploy-holds-backup-lock": (
        "scripts/deploy-backup-runner.sh", 'if ! flock -n 9; then', 'if false; then',
        ["tests/test_deploy_backup_runner.sh"]),
    "volume-listing-error-hidden": (
        "scripts/backup-app-data.sh",
        'if ! vols="$(ssh_run "$target" "$jump" "docker volume ls -q" 2>>"$LOG_FILE")"; then',
        'if ! vols="$(ssh_run "$target" "$jump" "docker volume ls -q" 2>/dev/null || true)"; then',
        ["tests/test_backup_app_data.sh"]),
    "sqlite-ignores-jump": (
        "scripts/backup-app-data.sh", '-e "$(ssh_cmd "$jump")" "$target:$snap"',
        '-e "ssh ${SSH_OPTS[*]}" "$target:$snap"', ["tests/test_backup_app_data.sh"]),
    "k3s-quiesce-without-resourceversion-test": (
        "scripts/k3s_maintenance.py",
        '    ops = [{"op": "test", "path": "/metadata/resourceVersion", "value": o["metadata"]["resourceVersion"]}]',
        '    ops = []', ["tests/test_backup_app_data.sh", "tests/test_k3s_maintenance.sh"]),
    "k3s-restore-overwrites-changed-count": (
        "scripts/k3s_maintenance.py", "        if now == int(want):", "        if True:",
        ["tests/test_k3s_maintenance.sh"]),
    "k3s-lease-not-exclusive": (
        "scripts/k3s_maintenance.py", 'if "AlreadyExists" not in r.stderr:', 'if True:',
        ["tests/test_k3s_maintenance.sh", "tests/test_k8s_context.sh", "tests/test_backup_app_data.sh"]),
    "deploy-k8s-ignores-pending-marks": (
        "scripts/deploy-k8s.sh", "km pending || rc=$?", "true", ["tests/test_k8s_context.sh"]),
    "health-check-cron-path": (
        "scripts/homelab-health-check.sh", 'export PATH="$PATH:${HEALTH_EXTRA_PATH:-/usr/local/bin}"', ":",
        ["tests/test_health_check.sh"]),
    "secrets-key-anyone-can-replace": (
        "scripts/backup-secrets.sh", '[ -z "$(find "$key" -perm /022)" ] || die', 'true || die', ["tests/test_backup_secrets.sh"]),
    "secrets-lost-key-is-silent": (
        "scripts/backup-secrets.sh", '  if compgen -G "$dest/secrets-*.tar.gpg" >/dev/null; then', '  if false; then',
        ["tests/test_backup_secrets.sh"]),
    "secrets-failure-ignored": (
        "scripts/backup-secrets.sh", '  die "archive or encryption failed"', '  true', ["tests/test_backup_secrets.sh"]),
    "plan-line-not-validated": (
        "scripts/backup-app-data.sh", '  if [ -n "$__bad" ]; then', '  if false; then', ["tests/test_backup_plan.sh"]),
    "preflight-forgets-stopped-guests": (
        "scripts/backup_plan.py", '            holds[int(g["id"])] =', '            if running: holds[int(g["id"])] =',
        ["tests/test_app_data_preflight.sh"]),
    "drift-ignores-changed-runner-files": (
        "scripts/check-backup-runner-drift.sh", '    elif [ "${have[$rel]}" != "$sum" ]; then', '    elif false; then',
        ["tests/test_drift_exit_codes.sh"]),
    "template-secret-types-unchecked": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml", "    that: _secrets_ok | bool", "    that: true",
        ["tests/test_compose_stack.sh"]),
    "template-secrets-unmigrated-ignored": (
        "iac/ansible/roles/compose_stack/tasks/stack.yml",
        "    that: _tmpl_file is file or (_tmpl_file | regex_replace('yml$', 'env')) is not file", "    that: true",
        ["tests/test_compose_stack.sh"]),
}


def tracked_copy(dest: Path) -> None:
    files = subprocess.run(["git", "-C", str(REPO), "ls-files", "-z", "-co", "--exclude-standard"],
                           capture_output=True, check=True).stdout.split(b"\0")
    for f in filter(None, files):
        src, dst = REPO / f.decode(), dest / f.decode()
        if src.is_file():
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst, follow_symlinks=False)
    for link in ("iac/ansible/.venv", "iac/ansible/collections", ".git"):
        if (REPO / link).exists() and not (dest / link).exists():
            (dest / link).parent.mkdir(parents=True, exist_ok=True)
            (dest / link).symlink_to(REPO / link)


def main(names: list[str]) -> int:
    chosen = names or list(MUTATIONS)
    caught = survived = broken = 0
    for name in chosen:
        path, find, repl, tests = MUTATIONS[name]
        with tempfile.TemporaryDirectory(prefix="homelab-mut.") as tmp:
            work = Path(tmp)
            tracked_copy(work)
            target = work / path
            text = target.read_text()
            if find == repl or text.count(find) != 1:
                print(f"STALE     {name}: text not found exactly once in {path}")
                broken += 1
                continue
            target.write_text(text.replace(find, repl))
            r = subprocess.run(["bash", "tests/run.sh", *tests], cwd=work, capture_output=True, text=True)
            if r.returncode == 1:
                print(f"caught    {name}")
                caught += 1
            elif r.returncode == 0:
                print(f"SURVIVED  {name}: {' '.join(tests)} still pass")
                survived += 1
            else:
                print(f"STALE     {name}: tests could not run (exit {r.returncode})")
                broken += 1
    print(f"{caught} caught, {survived} survived, {broken} stale")
    return 2 if broken else (1 if survived else 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
