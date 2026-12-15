#!/usr/bin/env python3
"""Reverse proxy that injects reasoning_effort: none and logs prompts for benchmarking."""
import http.server
import json
import urllib.request
import urllib.error
import sys
import os

TARGET = os.environ.get("OLLAMA_TARGET", "http://192.168.1.50:11434")
LISTEN = ("0.0.0.0", int(os.environ.get("PROXY_PORT", "11435")))
LOG_PATH = os.environ.get("PROXY_LOG", "/var/log/karakeep-prompts.jsonl")

class Proxy(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        content_length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(content_length) if content_length else b""

        if self.path.rstrip("/") in ("/v1/chat/completions", "/v1/chat/completions/"):
            try:
                data = json.loads(body)
                data["reasoning_effort"] = "none"
                # Log the prompt for benchmarking
                model = data.get("model", "unknown")
                messages = data.get("messages", [])
                # Count total prompt chars for sizing
                prompt_chars = sum(len(m.get("content", "")) for m in messages)
                with open(LOG_PATH, "a") as f:
                    f.write(json.dumps({
                        "model": model,
                        "prompt_chars": prompt_chars,
                        "num_messages": len(messages),
                        "messages": messages,
                    }) + "\n")
                body = json.dumps(data).encode()
            except json.JSONDecodeError:
                pass

        url = f"{TARGET}{self.path}"
        req = urllib.request.Request(url, data=body, method="POST")
        for k, v in self.headers.items():
            if k.lower() not in ("host", "content-length"):
                req.add_header(k, v)

        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                self.send_response(resp.status)
                for k, v in resp.getheaders():
                    if k.lower() != "transfer-encoding":
                        self.send_header(k, v)
                self.end_headers()
                self.wfile.write(resp.read())
        except urllib.error.HTTPError as e:
            self.send_response(e.code)
            for k, v in e.headers.items():
                if k.lower() != "transfer-encoding":
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(e.read())

    def do_GET(self):
        url = f"{TARGET}{self.path}"
        req = urllib.request.Request(url, method="GET")
        for k, v in self.headers.items():
            if k.lower() not in ("host",):
                req.add_header(k, v)

        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                self.send_response(resp.status)
                for k, v in resp.getheaders():
                    if k.lower() != "transfer-encoding":
                        self.send_header(k, v)
                self.end_headers()
                self.wfile.write(resp.read())
        except urllib.error.HTTPError as e:
            self.send_response(e.code)
            for k, v in e.headers.items():
                if k.lower() != "transfer-encoding":
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(e.read())

    def log_message(self, format, *args):
        if os.environ.get("PROXY_DEBUG"):
            sys.stderr.write(f"{self.address_string()} - {format % args}\n")

if __name__ == "__main__":
    server = Proxy(LISTEN, Handler)
    print(f"Ollama proxy listening on {LISTEN[0]}:{LISTEN[1]} -> {TARGET}", flush=True)
    print(f"Logging prompts to {LOG_PATH}", flush=True)
    server.serve_forever()
