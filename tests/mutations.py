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
    "k3s-restore-on-exit": (
        "scripts/backup-app-data.sh", "    k3s_restore || true\n", "    true\n",
        ["tests/test_backup_app_data.sh", "tests/test_backup_phase1.sh"]),
    "caddy-rollback-on-activation-failure": (
        "scripts/lib/caddy-node.sh", 'log "FAIL: activation failed"; rollback; exit 1',
        'log "FAIL: activation failed"; exit 1', ["tests/test_deploy_caddy.sh"]),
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
        "scripts/deploy-burndev-jobs.sh", '[ -z "$bad" ] || die "unsafe parent directories:"', 'true',
        ["tests/test_deploy_burndev_jobs.sh"]),
    "burndev-jobs-lock": (
        "scripts/deploy-burndev-jobs.sh", 'flock -n 9 || die', 'true || die',
        ["tests/test_deploy_burndev_jobs.sh"]),
    "runner-deploy-holds-backup-lock": (
        "scripts/deploy-backup-runner.sh", 'if ! flock -n 9; then', 'if false; then',
        ["tests/test_deploy_backup_runner.sh"]),
    "health-check-cron-path": (
        "scripts/homelab-health-check.sh", 'export PATH="$PATH:${HEALTH_EXTRA_PATH:-/usr/local/bin}"', ":",
        ["tests/test_health_check.sh"]),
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
