#!/usr/bin/env python3
"""One-off: docker-<stack>.tmpl.env -> docker-<stack>.tmpl.yml, values unchanged.

  iac/ansible/.venv/bin/python scripts/migrate-stack-secrets.py [SECRETS_DIR]

Delete this script and scripts/legacy_dotenv.py once every file is migrated.
It reads each file with the parser the deploy used until now, and publishes the
YAML beside it, mode 0600, only after reading it back shows identical values.
A .tmpl.yml that already exists is compared, never changed: the same values
count as migrated, anything else fails. It never deletes a secrets file and
never prints a value. Exit 1 if any file is not migrated.
"""
import json
import os
import sys
import tempfile
from pathlib import Path

import yaml

from legacy_dotenv import dotenv


def holds(path: Path, values: dict) -> bool:
    try:
        return yaml.safe_load(path.read_text()) == values
    except (OSError, UnicodeDecodeError, yaml.YAMLError):
        return False   # never reported: these errors quote the content


def migrate(source: Path) -> str:
    target = source.with_suffix(".yml")
    try:
        values = dotenv(source.read_text())
    except (OSError, ValueError) as exc:
        return f"FAILED  {source.name}: {exc if type(exc).__name__ == 'DotenvError' else 'cannot be read'}"
    # JSON strings are YAML double-quoted strings: nothing can be read back as
    # a number, a boolean or a template.
    text = json.dumps(values, indent=2, ensure_ascii=False) + "\n"
    if not target.exists():
        fd, tmp = tempfile.mkstemp(dir=source.parent, prefix=f".{target.name}.")   # 0600
        try:
            with os.fdopen(fd, "w") as f:
                f.write(text)
            if not holds(Path(tmp), values):
                return f"FAILED  {source.name}: a value would not read back unchanged; convert it by hand"
            try:
                os.link(tmp, target)   # atomic, and fails rather than replace
                return f"OK      {target.name}: {len(values)} value(s)"
            except FileExistsError:
                pass   # appeared meanwhile: compare it like any other
        finally:
            os.unlink(tmp)
    if holds(target, values):
        return f"ALREADY {target.name} holds the same values"
    return f"FAILED  {target.name} exists and does not hold the values of {source.name}; compare them by hand"


def main(argv):
    secrets = Path(argv[1]) if len(argv) > 1 else Path.home() / ".secrets"
    results = [migrate(s) for s in sorted(secrets.glob("docker-*.tmpl.env"))]
    print("\n".join(results) or f"nothing to migrate in {secrets}")
    return 1 if any(r.startswith("FAILED") for r in results) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
