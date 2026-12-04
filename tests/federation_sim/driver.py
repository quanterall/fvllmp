"""Scenarios for tests/federation_sim (run inside its Docker network).

Each DGX has 2 slots and lends 1 (federation_share_percent 50); the fake
vLLM takes 5 s per request. Every request comes from its own project
(a-agent-0, a-agent-1, ...), as from several agents: a single project may
use only 1 slot (the "default" profile), so one project alone never fills a
DGX. The fake vLLM counts per group ("a" = DGX-A's agents, "b" = DGX-B's).
Exit code 1 if any check fails."""
import json
import sys
import threading
import time
import urllib.error
import urllib.request

A, B = "http://proxy-a:8002", "http://proxy-b:8002"
STUB_A, STUB_B = "http://stub-a:8001", "http://stub-b:8001"
FAILS = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + ("  [%s]" % (detail,) if detail != "" else ""), flush=True)
    if not ok:
        FAILS.append(name)


def get(url, tries=3):
    for attempt in range(tries):
        try:
            return json.load(urllib.request.urlopen(url, timeout=10))
        except (urllib.error.URLError, TimeoutError):
            if attempt == tries - 1:
                raise
            time.sleep(1)


def post(url, body, headers=None, timeout=120):
    req = urllib.request.Request(url, json.dumps(body).encode(),
                                 {"content-type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read()[:300].decode("utf-8", "replace")}
    except Exception as e:  # noqa: BLE001 - report anything as a failed request
        return 0, {"error": repr(e)}


def chat(project, text):
    return {"model": "Qwen3-Coder-Next", "max_tokens": 8, "messages": [
        {"role": "system", "content": "You are a test agent.\ncwd: /home/test/" + project},
        {"role": "user", "content": text}]}


def post_stream(url, body, timeout=120):
    """A streamed request: (status, the streamed text joined) once [DONE]."""
    req = urllib.request.Request(url, json.dumps({**body, "stream": True}).encode(),
                                 {"content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            text = ""
            for raw in r:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:") or line == "data: [DONE]":
                    continue
                try:
                    delta = json.loads(line[5:])["choices"][0].get("delta", {})
                    text += delta.get("content") or ""
                except (ValueError, KeyError, IndexError):
                    pass
            return r.status, {"choices": [{"message": {"content": text}}]}
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read()[:300].decode("utf-8", "replace")}
    except Exception as e:  # noqa: BLE001
        return 0, {"error": repr(e)}


def served_by(resp):
    try:
        return resp["choices"][0]["message"]["content"].replace("served by ", "")
    except (KeyError, IndexError, TypeError):
        return "error: " + str(resp)[:160]


def burst(url, group, n, stagger=0.3, stream=False):
    """n requests from n projects of `group`, started `stagger` seconds apart
    (arrivals are never truly simultaneous, and the offload decision is taken
    on arrival). stream=True: as the coding agents send them."""
    out = [None] * n
    send = post_stream if stream else post

    def one(i):
        project = "%s-agent-%d" % (group, i)
        out[i] = send(url + "/v1/chat/completions", chat(project, "request from " + project))

    threads = []
    for i in range(n):
        t = threading.Thread(target=one, args=(i,))
        t.start()
        threads.append(t)
        time.sleep(stagger)
    return threads, out


def join(threads):
    for t in threads:
        t.join()


def find(d, key):
    if isinstance(d, dict):
        if key in d and not isinstance(d[key], (dict, list)):
            return d[key]
        for v in d.values():
            r = find(v, key)
            if r is not None:
                return r
    elif isinstance(d, list):
        for v in d:
            r = find(v, key)
            if r is not None:
                return r
    return None


def counter(url, key):
    return find(get(url + "/stats"), key) or 0


def reset_stubs():
    post(STUB_A + "/stub/reset", {})
    post(STUB_B + "/stub/reset", {})


def peers_available(url):
    return [p.get("status") for p in get(url + "/federation").get("peers", [])]


def wait_until_peer_available(url, timeout=20):
    """The offload decision reads a peer status polled every second, so right
    after a busy scenario it can still say "busy" (the safe side: the request
    then queues locally). Scenarios that expect an offload wait for "available"."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if "available" in peers_available(url):
            return True
        time.sleep(0.5)
    return False


# ── 0. Both up, each sees the other ─────────────────────────────────────────
deadline = time.time() + 120
seen = ([], [])
while time.time() < deadline:
    try:
        seen = (peers_available(A), peers_available(B))
        if "available" in seen[0] and "available" in seen[1]:
            break
    except Exception:  # noqa: BLE001 - still starting
        pass
    time.sleep(1)
check("both proxies up, each sees the other as available", "available" in seen[0] and "available" in seen[1], seen)
fed = get(B + "/scheduler").get("federation", {})
check("B lends 1 of its 2 slots", fed.get("share_slots") == 1 and fed.get("available") == 1, fed)
models = fed.get("models", {})
check("B lends per model: Qwen3-Coder-Next 1 slot, nomic-embed-text none",
      models.get("Qwen3-Coder-Next", {}).get("share_slots") == 1 and "nomic-embed-text" not in models, models)

# ── 1. Idle: a request stays on its own DGX ─────────────────────────────────
reset_stubs()
status, resp = post(A + "/v1/chat/completions", chat("a-solo", "alone"))
check("idle A serves its own request", status == 200 and served_by(resp) == "stub-a", (status, served_by(resp)))

# ── 2. Overflow: 3 on A -> 2 run on A, 1 on B ───────────────────────────────
reset_stubs()
wait_until_peer_available(A)
sent0, recv0 = counter(A, "federated_requests"), counter(B, "federated_requests_received")
threads, out = burst(A, "a", 3)
time.sleep(1.5)
during = get(B + "/scheduler").get("federation", {})
join(threads)
where = sorted(served_by(r) for _, r in out)
check("3 at once on A: 2 run on A, 1 on B", where == ["stub-a", "stub-a", "stub-b"], where)
check("meanwhile B reports its shared slot in use", during.get("in_use") == 1 and during.get("available") == 0, during)
sent, recv = counter(A, "federated_requests") - sent0, counter(B, "federated_requests_received") - recv0
check("A counted 1 offloaded, B counted 1 received", sent == 1 and recv == 1, (sent, recv))

# ── 2b. A project at its own limit overflows too ────────────────────────────
reset_stubs()
wait_until_peer_available(A)
capped = [None, None]


def one_capped(i):
    capped[i] = post(A + "/v1/chat/completions", chat("a-capped", "request %d from a-capped" % i))


threads = []
for i in range(2):
    t = threading.Thread(target=one_capped, args=(i,))
    t.start()
    threads.append(t)
    time.sleep(0.3)
join(threads)
where = sorted(served_by(r) for _, r in capped)
check("a project at its own 1-slot limit: its 2nd request runs on B", where == ["stub-a", "stub-b"], where)

# ── 3. The cap: 5 on A -> B never runs more than its 1 shared slot ──────────
reset_stubs()
wait_until_peer_available(A)
threads, out = burst(A, "a", 5)
join(threads)
stub_a, stub_b = get(STUB_A + "/stub/stats"), get(STUB_B + "/stub/stats")
check("5 at once on A: all answered", all(s == 200 for s, _ in out), [s for s, _ in out])
check("B ran at most 1 of A's requests at a time",
      stub_b["groups"].get("a", {}).get("max_in_flight", 0) <= 1, stub_b["groups"])
check("A ran at most its 2 slots at a time", stub_a["max_in_flight"] <= 2, stub_a["max_in_flight"])

# ── 4. Local agents first: A fills B's shared slot, B's own agents keep the other
reset_stubs()
wait_until_peer_available(A)
threads_a, out_a = burst(A, "a", 3)
time.sleep(1.0)
threads_b, out_b = burst(B, "b", 2)
join(threads_b)
join(threads_a)
stub_b = get(STUB_B + "/stub/stats")
check("B's own 2 requests answered on B", all(s == 200 and served_by(r) == "stub-b" for s, r in out_b),
      [(s, served_by(r)) for s, r in out_b])
check("on B at the same time: 1 slot for A, 1 for B's agents",
      stub_b["groups"].get("a", {}).get("max_in_flight") == 1 and stub_b["max_in_flight"] == 2,
      stub_b["groups"])
check("A's requests all answered", all(s == 200 for s, _ in out_a), [(s, served_by(r)) for s, r in out_a])

# ── 6. Streams hold their slot until the answer ends ───────────────────────
# The coding agents stream every request. A slot freed when the headers go
# out would let a DGX run more than its slots and report itself idle while
# busy, so the other DGX would send it work it cannot take.
reset_stubs()
wait_until_peer_available(A)
threads, out = burst(A, "a", 3, stream=True)
time.sleep(2.0)
during = get(A + "/scheduler")
join(threads)
where = sorted(served_by(r) for _, r in out)
stub_a = get(STUB_A + "/stub/stats")
check("3 streams at once on A: 2 run on A, 1 on B", where == ["stub-a", "stub-a", "stub-b"], where)
check("A ran at most its 2 slots at a time while streaming", stub_a["max_in_flight"] <= 2, stub_a["max_in_flight"])
sched = during.get("scheduler", during)
check("while the streams run, A's scheduler counts them", sched.get("in_flight_total") == 2,
      sched.get("in_flight_total"))

reset_stubs()
wait_until_peer_available(A)
threads, out = burst(A, "a", 5, stream=True)
join(threads)
stub_a, stub_b = get(STUB_A + "/stub/stats"), get(STUB_B + "/stub/stats")
check("5 streams at once on A: all answered", all(s == 200 and served_by(r).startswith("stub-") for s, r in out),
      [(s, served_by(r)) for s, r in out])
check("streaming: A at most 2 at a time, B at most 1 of A's",
      stub_a["max_in_flight"] <= 2 and stub_b["groups"].get("a", {}).get("max_in_flight", 0) <= 1,
      (stub_a["max_in_flight"], stub_b["groups"]))

# ── 7. A burst inside one poll window sends B only what B lends ────────────
# B's free slots are polled every second (every 5 in production). Without
# counting what it has already sent since the last poll, A would send every
# request that arrives in that window, and B would queue them behind its
# own agents instead of A running them when its own slot frees.
reset_stubs()
wait_until_peer_available(A)
sent0 = counter(A, "federated_requests")
threads, out = burst(A, "a", 6, stagger=0.02)
join(threads)
sent = counter(A, "federated_requests") - sent0
check("6 at once on A within one poll: exactly 1 sent to B", sent == 1, sent)
check("and all 6 answered", all(s == 200 for s, _ in out), [s for s, _ in out])

# ── 8. A model that lives on the other DGX ─────────────────────────────────
# A has no vision model (not enough memory); its model_registry places it on
# B. Every request for it goes to B, idle or not, streamed or not.
reset_stubs()
wait_until_peer_available(A)
placed0 = counter(A, "placed_requests")
vision = {**chat("a-vision", "what is in this picture"), "model": "Qwen2.5-VL-7B-Instruct"}
status, resp = post(A + "/v1/chat/completions", vision)
check("idle A sends a model placed on B to B", status == 200 and served_by(resp) == "stub-b",
      (status, served_by(resp)))
status, resp = post_stream(A + "/v1/chat/completions", vision)
check("streamed too", status == 200 and served_by(resp) == "stub-b", (status, served_by(resp)))
stub_a = get(STUB_A + "/stub/stats")
check("A's own vLLM never saw them", stub_a["requests"] == 0, stub_a["requests"])
check("A counted 2 placed requests", counter(A, "placed_requests") - placed0 == 2,
      counter(A, "placed_requests") - placed0)
targets = {t["model"]: t["endpoint"] for t in get(A + "/routing/targets").get("targets", [])}
check("A advertises where the vision model runs", targets.get("Qwen2.5-VL-7B-Instruct") == "peer:dgx-b",
      targets.get("Qwen2.5-VL-7B-Instruct"))

# A model placed on a DGX that cannot be reached is an error, never an
# answer from the model that does run here.
reset_stubs()
status, resp = post(A + "/v1/chat/completions", {**chat("a-ghost", "anyone?"), "model": "ghost-model"})
stub_a = get(STUB_A + "/stub/stats")
check("a model placed on an unknown DGX: 503, model_unavailable",
      status == 503 and "model_unavailable" in json.dumps(resp), (status, str(resp)[:160]))
check("and A's own model did not answer it", stub_a["requests"] == 0, stub_a["requests"])

# ── 4b. Truly simultaneous: one project allowed both of A's slots ──────────
# The bursts above are staggered. Here 3 requests leave together from a
# project allowed 2 slots: deciding on arrival and taking the slot later let
# all 3 see A's free slots, and the third queued on A while B had one free
# (found on the real DGX, 2026-10-10). The slot is now taken as it is chosen.
reset_stubs()
wait_until_peer_available(A)
status, _ = post(A + "/admin/profiles", {"project": "a-wide", "priority": 5, "max_concurrent": 2})
check("a project can be given both of A's slots", status == 200, status)
sent0 = counter(A, "federated_requests")
gate = threading.Barrier(3)
wide = [None] * 3


def one_wide(i):
    gate.wait()
    wide[i] = post(A + "/v1/chat/completions", chat("a-wide", "request %d from a-wide" % i))


threads = [threading.Thread(target=one_wide, args=(i,)) for i in range(3)]
for t in threads:
    t.start()
join(threads)
where = sorted(served_by(r) for _, r in wide)
check("3 at the same instant from a 2-slot project: 2 on A, 1 on B",
      where == ["stub-a", "stub-a", "stub-b"], where)
check("and A counted exactly 1 sent", counter(A, "federated_requests") - sent0 == 1,
      counter(A, "federated_requests") - sent0)
post(A + "/admin/profiles", {"project": "a-wide", "delete": True})

# ── 5. A wrong token buys nothing ───────────────────────────────────────────
recv0 = counter(B, "federated_requests_received")
status, resp = post(B + "/v1/chat/completions", chat("x-intruder", "pretending to be a peer"),
                    {"x-proxy-auth": "0" * 64, "x-proxy-preprocessed": "true"})
check("wrong token: handled as an ordinary local request, not as a peer's",
      counter(B, "federated_requests_received") == recv0, (status, served_by(resp)))

print("\n%s: %d check(s) failed" % ("FAILED" if FAILS else "PASSED", len(FAILS)), flush=True)
sys.exit(1 if FAILS else 0)
