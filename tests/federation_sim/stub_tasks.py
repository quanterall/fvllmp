"""A stand-in for a node's gate relay-tasks location and its task runner, for
the three-DGX bench (docs/RELAY-DESIGN.md §12): it refuses calls without the
relay-tasks key (as the gate does), records who the gate would name as the
sender (x-relay-from, x-relay-via, x-fed-app), and answers a small TES subset
and the data route. GET /stub/seen: what it recorded."""
import hashlib
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = os.environ["RELAY_TASKS_KEY"]
lock = threading.Lock()
seen, blobs, tasks = [], {}, {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj=None, raw=None, headers=None):
        data = raw if raw is not None else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/octet-stream" if raw is not None else "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def gate(self):
        if self.path.startswith("/stub/seen"):
            with lock:
                self.reply(200, seen)
            return False
        if self.headers.get("x-relay-tasks-key") != KEY:
            self.reply(403, {"error": "not this node's vllm-proxy"})
            return False
        with lock:
            seen.append({"method": self.command, "path": self.path, "from": self.headers.get("x-relay-from"),
                         "via": self.headers.get("x-relay-via"), "app": self.headers.get("x-fed-app")})
        return True

    def do_GET(self):
        if not self.gate():
            return
        if self.path.startswith("/ga4gh/tes/v1/service-info"):
            return self.reply(200, {"name": "stub-tasks-c", "fvllmp": {"node": "dgx-c", "accepts_you": True, "free_slots": 1}})
        if self.path.startswith("/ga4gh/tes/v1/tasks/"):
            t = tasks.get(self.path.rsplit("/", 1)[1])
            return self.reply(200, t) if t else self.reply(404, {"error": "no such task"})
        if self.path.startswith("/fed/data/sha256/"):
            b = blobs.get(self.path.rsplit("/", 1)[1])
            if b is None:
                return self.reply(404, {"error": "no such data"})
            rng = self.headers.get("range")
            if rng and rng.startswith("bytes="):
                a, _, z = rng[6:].partition("-")
                a, z = int(a), int(z) if z else len(b) - 1
                return self.reply(206, raw=b[a:z + 1], headers={"content-range": "bytes %d-%d/%d" % (a, z, len(b))})
            return self.reply(200, raw=b)
        self.reply(404, {"error": "not found"})

    def do_PUT(self):
        if not self.gate():
            return
        n = int(self.headers.get("content-length") or 0)
        b = self.rfile.read(n)
        h = self.path.rsplit("/", 1)[1]
        if hashlib.sha256(b).hexdigest() != h:
            return self.reply(422, {"error": "content does not hash to its name"})
        blobs[h] = b
        self.reply(201, {"sha256": h, "size": len(b)})

    def do_POST(self):
        if not self.gate():
            return
        n = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        if self.path.rstrip("/") == "/ga4gh/tes/v1/tasks":
            tid = "task-%d" % (len(tasks) + 1)
            tasks[tid] = {"id": tid, "state": "COMPLETE", "name": body.get("name")}
            return self.reply(200, {"id": tid})
        self.reply(404, {"error": "not found"})


ThreadingHTTPServer(("0.0.0.0", 18110), Handler).serve_forever()
