#!/usr/bin/env python3
"""Drive iac/docker/archives/karakeep/proxy.py against a fake upstream.

Usage: karakeep_proxy_check.py SCENARIO WORKDIR ; prints JSON results.
Everything listens on 127.0.0.1 only.
"""
import http.server, json, os, socket, subprocess, sys, threading, time, urllib.request, urllib.error

scenario, work = sys.argv[1], sys.argv[2]
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROXY = os.path.join(ROOT, "iac/docker/archives/karakeep/proxy.py")


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


seen = []


class Up(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        seen.append(json.loads(body) if body else None)
        if scenario == "slow":
            time.sleep(3)
        out = json.dumps({"ok": True}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    do_GET = do_POST
    def log_message(self, *a): pass


up_port, px_port = free_port(), free_port()
if scenario != "down":
    http.server.ThreadingHTTPServer.request_queue_size = 64
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", up_port), Up)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
env = dict(os.environ, OLLAMA_TARGET=f"http://127.0.0.1:{up_port}", PROXY_PORT=str(px_port),
           PROXY_LOG=os.path.join(work, "p.jsonl"), PROXY_TIMEOUT="1", PROXY_MAX_BODY="1000",
           PROXY_LOG_MAX_BYTES="600", PROXY_LOG_BACKUPS="1")
env.update(json.loads(os.environ.get("PROXY_ENV", "{}")))
proc = subprocess.Popen([sys.executable, PROXY], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
for _ in range(100):
    try:
        socket.create_connection(("127.0.0.1", px_port), 0.2).close(); break
    except OSError:
        if proc.poll() is not None:
            print(json.dumps({"startup_exit": proc.returncode, "out": proc.stdout.read().decode()})); sys.exit(0)
        time.sleep(0.05)


def post(body, headers=None):
    req = urllib.request.Request(f"http://127.0.0.1:{px_port}/v1/chat/completions", data=body, method="POST",
                                 headers=headers or {"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


chat = json.dumps({"model": "m", "messages": [{"role": "user", "content": "SECRET-PAGE-TEXT"}]}).encode()
res = {}
if scenario in ("ok", "down", "slow"):
    res["status"], res["body"] = post(chat)
elif scenario == "big":
    res["status"], res["body"] = post(b"x" * 2000)
elif scenario == "badlen":
    s = socket.create_connection(("127.0.0.1", px_port))
    s.sendall(b"POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n")
    res["status"] = int(s.recv(100).split()[1]); s.close()
elif scenario == "many":
    codes = []
    threads = [threading.Thread(target=lambda: codes.append(post(chat)[0])) for _ in range(30)]
    [t.start() for t in threads]; [t.join() for t in threads]
    res["status"] = 200 if codes == [200] * 30 else codes
res["upstream_saw_effort"] = [d.get("reasoning_effort") for d in seen if isinstance(d, dict)]
res["alive"] = proc.poll() is None
# The proxy logs after it has answered: give the line time to land before
# stopping it (under parallel test load it can lag the response). With 30
# concurrent requests, wait until the files have stopped changing.
def log_sizes():
    """Sizes by name; {} while a rotation renames a file under us."""
    try:
        return {f: os.path.getsize(os.path.join(work, f)) for f in os.listdir(work) if f.startswith("p.jsonl")}
    except FileNotFoundError:
        return {}


if env.get("PROXY_LOG_PROMPTS", "stats") != "off":
    last = None
    for _ in range(100):
        now = log_sizes()
        if any(now.values()) and (scenario != "many" or now == last):
            break
        last = now
        time.sleep(0.2 if scenario == "many" else 0.05)
proc.terminate(); proc.wait(5)
logs = sorted(f for f in os.listdir(work) if f.startswith("p.jsonl"))
res["logs"] = logs
res["log_text"] = "".join(open(os.path.join(work, f)).read() for f in logs)
res["log_lines_valid"] = all(json.loads(l) is not None for l in res["log_text"].splitlines())
print(json.dumps(res))
