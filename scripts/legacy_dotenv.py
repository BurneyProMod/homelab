"""The .env parser the deploy used before template secrets became YAML, kept
only for scripts/migrate-stack-secrets.py. Delete both once migrated.

dotenv(text) -> {KEY: value}: parse a .env file the way Docker Compose does.

Rules (Compose "env_file" format):
  - blank lines and lines starting with `#` are ignored;
  - an optional `export ` prefix is dropped;
  - KEY must match [A-Za-z_][A-Za-z0-9_.-]*; spaces around `=` are allowed;
  - unquoted values are trimmed, and ` #` starts an inline comment;
  - 'single-quoted' values are literal;
  - "double-quoted" values understand \\n \\r \\t \\\\ \\" and may span lines.
Interpolation (`$VAR`, `${VAR}`) in unquoted or double-quoted values is not
supported here and is an error: single-quote the value to keep a literal `$`.
Errors name the line number and key, never the value.
"""

import re

KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_.-]*")
ESC = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "$": "$"}


class DotenvError(ValueError):
    """Names the line and key, never a value."""


def dotenv(text):
    out = {}
    lines = (text or "").splitlines()
    i = 0
    while i < len(lines):
        no = i + 1
        line = lines[i].strip()
        i += 1
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        if "=" not in line:
            raise DotenvError(f"dotenv line {no}: expected KEY=value")
        key, rest = line.split("=", 1)
        key = key.strip()
        if not KEY.fullmatch(key):
            raise DotenvError(f"dotenv line {no}: invalid key")
        rest = rest.lstrip()
        if rest.startswith("'"):
            end = rest.find("'", 1)
            if end < 0:
                raise DotenvError(f"dotenv line {no}: {key}: unterminated single quote")
            value, tail = rest[1:end], rest[end + 1:]
        elif rest.startswith('"'):
            buf, j, chunk = [], 1, rest
            while True:
                if j >= len(chunk):
                    if i >= len(lines):
                        raise DotenvError(f"dotenv line {no}: {key}: unterminated double quote")
                    buf.append("\n")
                    chunk, j = lines[i], 0
                    i += 1
                    continue
                c = chunk[j]
                if c == "\\" and j + 1 < len(chunk):
                    buf.append(ESC.get(chunk[j + 1], "\\" + chunk[j + 1]))
                    j += 2
                    continue
                if c == '"':
                    break
                if c == "$":
                    raise DotenvError(f"dotenv line {no}: {key}: interpolation is not supported; single-quote the value")
                buf.append(c)
                j += 1
            value, tail = "".join(buf), chunk[j + 1:]
        else:
            value = re.split(r"\s#", rest, maxsplit=1)[0].strip()
            tail = ""
            if "$" in value:
                raise DotenvError(f"dotenv line {no}: {key}: interpolation is not supported; single-quote the value")
        tail = tail.strip()
        if tail and not tail.startswith("#"):
            raise DotenvError(f"dotenv line {no}: {key}: unexpected text after the closing quote")
        out[key] = value
    return out
