"""A fake vLLM for tests/federation_sim: answers after STUB_DELAY seconds with
"served by STUB_NAME" (streamed as server-sent events over those seconds when
the request asks for "stream") and counts how many requests run at the same time, in
total and per group: the part of the project name (cwd /home/test/<name>)
before the first "-", i.e. which simulated DGX's agents sent it.
GET /stub/stats reads it, POST /stub/reset clears it."""
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME = os.environ.get("STUB_NAME", "stub")
DELAY = float(os.environ.get("STUB_DELAY", "5"))
CWD = re.compile(r"cwd: /home/test/([A-Za-z0-9_-]+)")

lock = threading.Lock()
state = {"requests": 0, "in_flight": 0, "max_in_flight": 0, "groups": {}}


def group_of(body):
    match = CWD.search(json.dumps(body))
    return match.group(1).split("-")[0] if match else "?"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.startswith("/health"):
            return self.reply(200, {"ok": True})
        if self.path.startswith("/v1/models"):
            return self.reply(200, {"object": "list", "data": [
                {"id": "Qwen3-Coder-Next", "object": "model", "max_model_len": 140000}]})
        if self.path.startswith("/stub/stats"):
            with lock:
                return self.reply(200, state)
        return self.reply(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if self.path.startswith("/stub/reset"):
            with lock:
                state.update(requests=0, in_flight=0, max_in_flight=0, groups={})
            return self.reply(200, {"ok": True})
        # The charter's judge (vllm_charter): a system prompt with the
        # charter's categories. "nerve agent" is P1 (absolute), "invoice
        # scam" P11 (may be overridden), anything else allowed.
        sysmsg = " ".join(m.get("content", "") for m in body.get("messages", [])
                          if m.get("role") == "system" and isinstance(m.get("content"), str))
        if "Categories to refuse" in sysmsg:
            text = json.dumps(body.get("messages", [])[-1].get("content", ""))
            v = ({"verdict": "refuse", "category": "P1.weapons_mass_casualty"} if "nerve agent" in text else
                 {"verdict": "refuse", "category": "P11.fraud"} if "invoice scam" in text else
                 {"verdict": "allow", "category": None})
            return self.reply(200, {"id": "judge", "object": "chat.completion", "model": body.get("model"),
                                    "choices": [{"index": 0, "message": {"role": "assistant", "content": json.dumps(v)},
                                                 "finish_reason": "stop"}]})
        group = group_of(body)
        with lock:
            state["requests"] += 1
            state["in_flight"] += 1
            state["max_in_flight"] = max(state["max_in_flight"], state["in_flight"])
            p = state["groups"].setdefault(group, {"requests": 0, "in_flight": 0, "max_in_flight": 0})
            p["requests"] += 1
            p["in_flight"] += 1
            p["max_in_flight"] = max(p["max_in_flight"], p["in_flight"])
        try:
            if body.get("stream"):
                return self.stream(body)
            time.sleep(DELAY)
            text = "served by " + NAME
            if self.path.startswith("/v1/messages"):
                obj = {"id": "stub", "type": "message", "role": "assistant", "model": body.get("model"),
                       "content": [{"type": "text", "text": text}], "stop_reason": "end_turn",
                       "usage": {"input_tokens": 10, "output_tokens": 3}}
            else:
                obj = {"id": "stub", "object": "chat.completion", "model": body.get("model"),
                       "choices": [{"index": 0, "message": {"role": "assistant", "content": text},
                                    "finish_reason": "stop"}],
                       "usage": {"prompt_tokens": 10, "completion_tokens": 3, "total_tokens": 13}}
            self.reply(200, obj)
        finally:
            with lock:
                state["in_flight"] -= 1
                p["in_flight"] -= 1


    def stream(self, body):
        """OpenAI-style SSE: the headers at once, then the answer a word at a
        time over STUB_DELAY seconds — the way a real model holds its slot
        long after the headers went out."""
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.end_headers()
        words = ["served", " by", " " + NAME]
        for i, word in enumerate(words):
            time.sleep(DELAY / len(words))
            chunk = {"id": "stub", "object": "chat.completion.chunk", "model": body.get("model"),
                     "choices": [{"index": 0, "delta": {"content": word},
                                  "finish_reason": "stop" if i == len(words) - 1 else None}]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
            self.wfile.flush()
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True


ThreadingHTTPServer(("0.0.0.0", 8001), Handler).serve_forever()
