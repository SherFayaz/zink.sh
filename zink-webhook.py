#!/usr/bin/env python3
"""zink webhook: GitHub push event -> `zink deploy`.

Standard library only. Listens on 127.0.0.1 (put nginx + TLS in front of it:
`zink webhook enable your.domain.com`). Every request must carry a valid
X-Hub-Signature-256 HMAC made with /etc/zink/webhook.secret.

A push triggers a deploy for every instance that has a repository with the same
URL and branch registered (`zink repo add`). Deploys to the same instance are
serialised by zink itself (`--wait`), so rapid pushes queue instead of colliding.
"""
import argparse
import glob
import hashlib
import hmac
import json
import os
import re
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ETC = os.environ.get("ZINK_ETC", "/etc/zink")
ZINK = os.environ.get("ZINK_BIN", "/usr/local/bin/zink")
SECRET_FILE = os.path.join(ETC, "webhook.secret")
NAME_RE = re.compile(r"^[a-z][a-z0-9-]{1,30}[a-z0-9]$")
MAX_BODY = 5 * 1024 * 1024


def norm(url):
    """github.com/owner/repo for https://, ssh:// and git@host:owner/repo forms."""
    u = url.strip().lower()
    u = re.sub(r"^(https?|ssh|git)://", "", u)
    u = re.sub(r"^[^@/]+@", "", u)
    if re.match(r"^[^/]+:[^0-9]", u):
        u = u.replace(":", "/", 1)
    return re.sub(r"\.git$", "", u).rstrip("/")


def targets(urls, branch):
    """Instances whose registered repos match any of `urls` on `branch`."""
    wanted = {norm(u) for u in urls if u}
    found = []
    for path in sorted(glob.glob(os.path.join(ETC, "instances", "*.repos"))):
        name = os.path.basename(path)[: -len(".repos")]
        if not NAME_RE.match(name):
            continue
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                parts = line.rstrip("\n").split("|")
                if len(parts) >= 3 and norm(parts[1]) in wanted and parts[2] == branch:
                    found.append(name)
                    break
    return found


def verify(secret, body, header):
    if not header or not header.startswith("sha256="):
        return False
    digest = hmac.new(secret, body, hashlib.sha256).hexdigest()
    return hmac.compare_digest("sha256=" + digest, header)


class Handler(BaseHTTPRequestHandler):
    server_version = "zink-webhook"

    def _reply(self, code, payload):
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        print("webhook: " + fmt % args, flush=True)

    def do_GET(self):
        if self.path == "/health":
            self._reply(200, {"status": "ok"})
        else:
            self._reply(404, {"error": "not found"})

    def do_POST(self):
        if self.path.split("?")[0] != "/hook":
            return self._reply(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self._reply(400, {"error": "bad length"})
        if length <= 0 or length > MAX_BODY:
            return self._reply(413, {"error": "bad body size"})
        body = self.rfile.read(length)

        try:
            with open(SECRET_FILE, "rb") as fh:
                secret = fh.read().strip()
        except OSError:
            return self._reply(500, {"error": "webhook secret not configured"})
        if not verify(secret, body, self.headers.get("X-Hub-Signature-256")):
            return self._reply(401, {"error": "bad signature"})

        event = self.headers.get("X-GitHub-Event", "")
        if event == "ping":
            return self._reply(200, {"pong": True})
        if event != "push":
            return self._reply(202, {"ignored": event})

        try:
            payload = json.loads(body)
            ref = payload["ref"]
            repo = payload["repository"]
        except (ValueError, KeyError, TypeError):
            return self._reply(400, {"error": "bad payload"})
        if not ref.startswith("refs/heads/") or payload.get("deleted"):
            return self._reply(202, {"ignored": ref})
        branch = ref[len("refs/heads/"):]

        urls = [repo.get("clone_url"), repo.get("ssh_url"), repo.get("html_url"), repo.get("git_url")]
        hit = targets(urls, branch)
        for name in hit:
            # list-form args: nothing from the payload ever reaches a shell
            subprocess.Popen([ZINK, "deploy", name, "--wait", "--yes"])
            print("webhook: deploy queued for %s (%s)" % (name, branch), flush=True)
        return self._reply(202, {"deploying": hit})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=9000)
    args = ap.parse_args()
    srv = ThreadingHTTPServer((args.host, args.port), Handler)
    print("webhook: listening on %s:%d" % (args.host, args.port), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
