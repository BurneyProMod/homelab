#!/usr/bin/env python3
"""One-off: docker-<stack>.tmpl.env -> docker-<stack>.tmpl.yml, values unchanged.

  iac/ansible/.venv/bin/python scripts/migrate-stack-secrets.py [SECRETS_DIR]

Delete this script once every file is migrated. It reads each file with the
parser the deploy used until now (taken from git history), writes the YAML
beside it with mode 0600, and reads it back to confirm every value is
identical. It never overwrites or deletes anything and never prints a value.
Exit 1 if any file was not migrated.
"""
import json
import os
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
PARSER = "iac/ansible/roles/compose_stack/filter_plugins/dotenv.py"


def old_parser():
    def git(*args):
        return subprocess.run(["git", "-C", str(ROOT), *args], check=True,
                              capture_output=True, text=True).stdout
    removed = git("log", "-1", "--format=%H", "--diff-filter=D", "--", PARSER).strip()
    scope = {}
    exec(git("show", f"{removed}^:{PARSER}" if removed else f"HEAD:{PARSER}"), scope)
    return scope["dotenv"]


def migrate(source: Path, parse) -> str:
    target = source.with_suffix(".yml")
    if target.exists():
        return f"SKIPPED {target.name} already exists"
    try:
        values = parse(source.read_text())
    except Exception as exc:  # noqa: BLE001 - the parser's messages carry no values
        return f"FAILED  {source.name}: {exc}"
    # JSON strings are YAML double-quoted strings: nothing can be read back as
    # a number, a boolean or a template.
    text = json.dumps(values, indent=2, ensure_ascii=False) + "\n"
    try:
        same = yaml.safe_load(text) == values
    except yaml.YAMLError:
        same = False
    if not same:
        return f"FAILED  {source.name}: a value would not read back unchanged; convert it by hand"
    with os.fdopen(os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        f.write(text)
    return f"OK      {target.name}: {len(values)} value(s)"


def main(argv):
    secrets = Path(argv[1]) if len(argv) > 1 else Path.home() / ".secrets"
    parse = old_parser()
    results = [migrate(s, parse) for s in sorted(secrets.glob("docker-*.tmpl.env"))]
    print("\n".join(results) or f"nothing to migrate in {secrets}")
    return 1 if any(r.startswith("FAILED") for r in results) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
