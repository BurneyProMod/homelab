#!/usr/bin/env python3
"""Reverse proxy in front of Ollama for Karakeep.

Injects `reasoning_effort: none` into chat completions and logs one line per
chat request. Settings (environment):

  OLLAMA_TARGET        upstream base URL (default http://192.168.1.50:11434)
  PROXY_PORT           listen port (default 11435)
  PROXY_LOG            log file (default /var/log/karakeep-prompts.jsonl)
  PROXY_LOG_PROMPTS    off   - log nothing
                       stats - model, sizes, message count, status (default)
                       full  - stats plus the full messages; they contain the
                               text of saved pages, so only for a deliberate
                               benchmarking session
  PROXY_LOG_MAX_BYTES  rotate the log at this size (default 5 MiB)
  PROXY_LOG_BACKUPS    rotated files kept (default 2)
  PROXY_MAX_BODY       largest request body accepted (default 16 MiB) -> 413
  PROXY_TIMEOUT        upstream timeout in seconds for POST (default 120);
                       GET uses min(30, PROXY_TIMEOUT)
  PROXY_DEBUG          set to log every request line to stderr

Upstream failures are answered, not dropped: 502 when the upstream cannot be
reached, 504 on timeout, with a small JSON error body.
"""
import http.server
import json
import logging
import logging.handlers
import os
import socket
import sys
import time
import urllib.error
import urllib.request

TARGET = os.environ.get("OLLAMA_TARGET", "http://192.168.1.50:11434").rstrip("/")
LISTEN = ("0.0.0.0", int(os.environ.get("PROXY_PORT", "11435")))
LOG_PATH = os.environ.get("PROXY_LOG", "/var/log/karakeep-prompts.jsonl")
LOG_MODE = os.environ.get("PROXY_LOG_PROMPTS", "stats").strip().lower()
LOG_MAX_BYTES = int(os.environ.get("PROXY_LOG_MAX_BYTES", str(5 * 1024 * 1024)))
LOG_BACKUPS = int(os.environ.get("PROXY_LOG_BACKUPS", "2"))
MAX_BODY = int(os.environ.get("PROXY_MAX_BODY", str(16 * 1024 * 1024)))
TIMEOUT = float(os.environ.get("PROXY_TIMEOUT", "120"))
CHAT_PATHS = ("/v1/chat/completions",)
HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer",
              "upgrade", "proxy-authorization", "proxy-authenticate"}

if LOG_MODE not in ("off", "stats", "full"):
    sys.exit(f"PROXY_LOG_PROMPTS must be off, stats or full, not {LOG_MODE!r}")

prompt_log = logging.getLogger("karakeep-proxy.prompts")
prompt_log.propagate = False
prompt_log.setLevel(logging.INFO)
if LOG_MODE != "off":
    # RotatingFileHandler serialises writes from the handler threads.
    _h = logging.handlers.RotatingFileHandler(LOG_PATH, maxBytes=LOG_MAX_BYTES,
                                              backupCount=LOG_BACKUPS, encoding="utf-8")
    _h.setFormatter(logging.Formatter("%(message)s"))
    prompt_log.addHandler(_h)


def _content_chars(messages):
    total = 0
    for m in messages if isinstance(messages, list) else []:
        c = m.get("content", "") if isinstance(m, dict) else ""
        if isinstance(c, str):
            total += len(c)
        elif isinstance(c, list):  # multimodal parts
            total += sum(len(p.get("text", "")) for p in c if isinstance(p, dict))
    return total


class Proxy(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64  # socketserver's default of 5 refuses bursts


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _send_json(self, code, message):
        body = json.dumps({"error": {"message": message, "type": "proxy_error"}}).encode()
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _relay(self, status, headers, body):
        try:
            self.send_response(status)
            for k, v in headers:
                if k.lower() not in HOP_BY_HOP and k.lower() != "content-length":
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # client went away

    def _forward(self, method, body, timeout):
        req = urllib.request.Request(f"{TARGET}{self.path}", data=body, method=method)
        for k, v in self.headers.items():
            if k.lower() not in HOP_BY_HOP and k.lower() not in ("host", "content-length"):
                req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status, headers, data = resp.status, resp.getheaders(), resp.read()
        except urllib.error.HTTPError as e:
            status, headers, data = e.code, list(e.headers.items()), e.read()
        except (TimeoutError, socket.timeout):
            self._send_json(504, f"upstream {TARGET} timed out after {timeout:g}s")
            return 504
        except urllib.error.URLError as e:
            if isinstance(e.reason, (TimeoutError, socket.timeout)):
                self._send_json(504, f"upstream {TARGET} timed out after {timeout:g}s")
                return 504
            self._send_json(502, f"upstream {TARGET} unreachable: {e.reason}")
            return 502
        except (ConnectionError, OSError) as e:
            self._send_json(502, f"upstream {TARGET} failed: {e}")
            return 502
        self._relay(status, headers, data)
        return status

    def _read_body(self):
        raw = self.headers.get("Content-Length")
        if raw is None:
            return b""
        try:
            n = int(raw)
            if n < 0:
                raise ValueError
        except ValueError:
            self._send_json(400, "invalid Content-Length")
            return None
        if n > MAX_BODY:
            self._send_json(413, f"request body {n} bytes exceeds PROXY_MAX_BODY {MAX_BODY}")
            self.close_connection = True
            return None
        return self.rfile.read(n)

    def do_POST(self):
        body = self._read_body()
        if body is None:
            return
        record = None
        if self.path.split("?", 1)[0].rstrip("/") in CHAT_PATHS:
            try:
                data = json.loads(body)
                if isinstance(data, dict):
                    data["reasoning_effort"] = "none"
                    messages = data.get("messages", [])
                    record = {
                        "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                        "model": data.get("model", "unknown"),
                        "prompt_chars": _content_chars(messages),
                        "num_messages": len(messages) if isinstance(messages, list) else 0,
                    }
                    if LOG_MODE == "full":
                        record["messages"] = messages
                    body = json.dumps(data).encode()
            except (json.JSONDecodeError, UnicodeDecodeError):
                pass  # forwarded unchanged
        t0 = time.monotonic()
        status = self._forward("POST", body, TIMEOUT)
        if record is not None and LOG_MODE != "off":
            record["status"] = status
            record["seconds"] = round(time.monotonic() - t0, 2)
            try:
                prompt_log.info(json.dumps(record))
            except Exception as e:  # never fail a request over its log line
                sys.stderr.write(f"prompt log write failed: {e}\n")

    def do_GET(self):
        self._forward("GET", None, min(30.0, TIMEOUT))

    def log_message(self, format, *args):
        if os.environ.get("PROXY_DEBUG"):
            sys.stderr.write(f"{self.address_string()} - {format % args}\n")


def main():
    server = Proxy(LISTEN, Handler)
    print(f"Ollama proxy listening on {LISTEN[0]}:{LISTEN[1]} -> {TARGET}", flush=True)
    print(f"Prompt log: {LOG_MODE}" + ("" if LOG_MODE == "off" else f" -> {LOG_PATH}"), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
