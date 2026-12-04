"""Agent-loop test through pearl: realistic tool-use conversations in both
API formats, buffered and streamed. Every request carries a trace id and
the no-memory-write header, so nothing is stored. Checks, from each trace:
  - classify's query is the user's task, never the tool output
  - the memory write is skipped, with the reason pearl gave
  - whether the reply asked for more tools (forward's requested_tools)
"""
import json
import time
import urllib.request

from fvllmp_auth import pearl_headers

PEARL = "http://localhost:8500"
DASH = "http://localhost:9200"
TASK = "Fix the failing unit test in the auth middleware"
TOOL_OUTPUT = "FAILED tests/test_auth.py::test_refresh_token - expected 200, got 401"
SYSTEM = ("You are a coding agent. Use the run_shell tool to inspect the project.\n"
          "cwd: /fvllmp-sim/sim-loop-test")
OPENAI_TOOLS = [{"type": "function", "function": {
    "name": "run_shell", "description": "Run a shell command and return its output",
    "parameters": {"type": "object", "properties": {"command": {"type": "string"}},
                   "required": ["command"]}}}]
ANTHROPIC_TOOLS = [{"name": "run_shell", "description": "Run a shell command and return its output",
                    "input_schema": {"type": "object", "properties": {"command": {"type": "string"}},
                                     "required": ["command"]}}]

OPENAI_AFTER_TOOL = [
    {"role": "system", "content": SYSTEM},
    {"role": "user", "content": TASK},
    {"role": "assistant", "content": None, "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "run_shell", "arguments": json.dumps({"command": "make test"})}}]},
    {"role": "tool", "tool_call_id": "call_1", "content": TOOL_OUTPUT},
]
ANTHROPIC_AFTER_TOOL = [
    {"role": "user", "content": [{"type": "text", "text": TASK}]},
    {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_1", "name": "run_shell",
                                       "input": {"command": "make test"}}]},
    {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_1", "content": TOOL_OUTPUT},
                                 {"type": "text", "text": "<system-reminder>tests are in tests/</system-reminder>"}]},
]

CASES = [
    ("openai, first turn", "/v1/chat/completions", False,
     {"messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": TASK}],
      "tools": OPENAI_TOOLS}),
    ("openai, after tool", "/v1/chat/completions", False,
     {"messages": OPENAI_AFTER_TOOL, "tools": OPENAI_TOOLS}),
    ("openai, after tool, stream", "/v1/chat/completions", True,
     {"messages": OPENAI_AFTER_TOOL, "tools": OPENAI_TOOLS}),
    ("anthropic, after tool", "/v1/messages", False,
     {"system": SYSTEM, "messages": ANTHROPIC_AFTER_TOOL, "tools": ANTHROPIC_TOOLS}),
    ("anthropic, after tool, stream", "/v1/messages", True,
     {"system": SYSTEM, "messages": ANTHROPIC_AFTER_TOOL, "tools": ANTHROPIC_TOOLS}),
]


def send(path, body, stream, trace_id):
    body = dict(body, max_tokens=200, stream=stream, model="auto")
    req = urllib.request.Request(PEARL + path, json.dumps(body).encode(), {
        "Content-Type": "application/json",
        "x-fvllmp-trace": trace_id,
        "x-fvllmp-trace-no-persist": "1",
        **pearl_headers()})
    with urllib.request.urlopen(req, timeout=240) as resp:
        raw = resp.read().decode("utf-8", "replace")
    return resp.status, raw


def trace(trace_id):
    for _ in range(30):
        t = json.load(urllib.request.urlopen(DASH + "/api/trace/get?id=" + trace_id, timeout=10))
        if t["summary"]["status"] in ("done", "error", "stalled"):
            return t
        time.sleep(1)
    return t


def main():
    ok = True
    for i, (name, path, stream, body) in enumerate(CASES):
        tid = "tr_loop_%d_%d" % (int(time.time()), i)
        status, raw = send(path, body, stream, tid)
        t = trace(tid)
        ev = {(e["component"], e["step"], e["status"]): (e.get("detail") or {}) for e in t["events"]}
        query = ev.get(("pearl", "classify", "ok"), {}).get("query")
        fwd = ev.get(("pearl", "forward", "ok"), {})
        persist = next(((s, d) for (c, st, s), d in ev.items() if c == "pearl" and st == "persist"),
                       (None, {}))
        right_query = query == TASK
        ok &= right_query and status == 200
        print("%-30s HTTP %s | query is the task: %-5s | route %-11s | requested tools: %-5s | "
              "persist %s (%s)" % (name, status, right_query,
                                   ev.get(("pearl", "classify", "ok"), {}).get("route"),
                                   fwd.get("requested_tools", "n/a"), persist[0],
                                   persist[1].get("reason")))
        if not right_query:
            print("    query was:", repr(query)[:120])
    print("AGENT LOOP OK" if ok else "AGENT LOOP PROBLEMS")


main()
