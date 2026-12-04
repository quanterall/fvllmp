"""Checks for the three-DGX bench (tests/federation_sim/run3.sh), run inside
its Docker network in phases:

  setup   TLS links with pinned certificates, the charter rule, reach over
          two hops with split horizon, overflow A -> B, the gate's refusals
  silent  (C's gate stopped) B raises peer_down for dgx-c
  back    (C's gate started again) the alert resolves on B, and C has
          received what B queued for it

The bench's files are mounted at /bench (bench.json: who issued which
member token). Exit code 1 if any check fails."""
import json
import os
import ssl
import sys
import threading
import time
import urllib.error
import urllib.request

PROXY = {n: "http://proxy-%s:8002" % n for n in "abc"}
STUB = {n: "http://stub-%s:8001" % n for n in "abc"}
GATE = {n: "https://gate-%s:8402" % n for n in "abc"}
BENCH = json.load(open("/bench/bench.json"))
FAILS = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + ("  [%s]" % (detail,) if detail != "" else ""), flush=True)
    if not ok:
        FAILS.append(name)


def get(url, timeout=10):
    return json.load(urllib.request.urlopen(url, timeout=timeout))


def post(url, body, headers=None, timeout=120):
    req = urllib.request.Request(url, json.dumps(body).encode(),
                                 {"content-type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read()[:300].decode("utf-8", "replace")}
    except Exception as e:  # noqa: BLE001
        return 0, {"error": repr(e)}


def chat(project, text):
    return {"model": "Qwen3-Coder-Next", "max_tokens": 8, "messages": [
        {"role": "system", "content": "You are a test agent.\ncwd: /home/test/" + project},
        {"role": "user", "content": text}]}


def wait(what, fn, timeout=60, every=1.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            v = fn()
            if v:
                return v
        except Exception:  # noqa: BLE001 - keep waiting
            pass
        time.sleep(every)
    return None


def peers(n):
    return {p["name"]: p for p in get(PROXY[n] + "/federation").get("peers", [])}


def gate_call(target, cert_of, token, path="/scheduler"):
    """GET a gate as DGX cert_of would (its certificate, or none)."""
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE        # the gate's own pin is the proxies' business
    if cert_of:
        d = "/bench/%s/vllm_proxy_otp/federation/tls/" % cert_of
        ctx.load_cert_chain(d + "node.crt", d + "node.key")
    req = urllib.request.Request(GATE[target] + path, headers={"x-proxy-auth": token} if token else {})
    try:
        with urllib.request.urlopen(req, timeout=10, context=ctx) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception as e:  # noqa: BLE001 - a handshake refused
        return "refused: " + type(e).__name__


def gate_json(target, cert_of, token, path="/scheduler"):
    """GET a gate's JSON as DGX cert_of would."""
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    d = "/bench/%s/vllm_proxy_otp/federation/tls/" % cert_of
    ctx.load_cert_chain(d + "node.crt", d + "node.key")
    req = urllib.request.Request(GATE[target] + path, headers={"x-proxy-auth": token})
    with urllib.request.urlopen(req, timeout=10, context=ctx) as r:
        return json.load(r)


def relay_view(n):
    return get(PROXY[n] + "/federation").get("relay") or {}


def alerts(n):
    return get(PROXY[n] + "/federation/alerts").get("incidents", [])


def reach_of(view, model="Qwen3-Coder-Next"):
    """{hops: slots} for a model in a reach / reachable map."""
    return {e["hops"]: e["slots"] for e in (view or {}).get(model, [])}


# ── Phases ──────────────────────────────────────────────────────────────────

def setup():
    links = {"a": ["dgx-b"], "b": ["dgx-a", "dgx-c"], "c": ["dgx-b"]}
    ok = wait("all links up", lambda: all(
        all(peers(n).get(p, {}).get("status") in ("available", "busy") for p in ps) for n, ps in links.items()), 90)
    check("every pair answers its polls over the gates", bool(ok),
          {n: {p: v.get("status") for p, v in peers(n).items()} for n in "abc"})

    for n, ps in links.items():
        for p in ps:
            v = peers(n)[p]
            check("%s -> %s over TLS with a pinned certificate" % (n, p),
                  v["url"].startswith("https://") and bool(v.get("tls_pin")), v["url"])
    check("A has no link to C (not paired)", "dgx-c" not in peers("a"))

    for n in "abc":
        c = get(PROXY[n] + "/federation")["charter"]
        check("%s: charter required, its versions accepted (the chain, oldest first)" % n,
              c["required"] and len(c["accepted"]) >= 1, len(c["accepted"]))
    check("A - B share a charter version", peers("a")["dgx-b"]["charter"]["ok"])
    check("B - C share a charter version", peers("b")["dgx-c"]["charter"]["ok"])

    # Reach: A lends 2 coder slots, B 1, C 1 (make_config3.py). Idle, so all free.
    ra = wait("reach on A", lambda: reach_of(get(PROXY["a"] + "/federation")["reach"]).get(2) and
              reach_of(get(PROXY["a"] + "/federation")["reach"]), 30)
    check("A reaches B's slot at hop 1 and C's at hop 2", ra == {1: 1, 2: 1}, ra)
    a_sees_b = reach_of(peers("a")["dgx-b"].get("reachable"))
    check("split horizon: B tells A only its own slot and C's (not A's two)", a_sees_b == {0: 1, 1: 1}, a_sees_b)
    c_sees_b = reach_of(peers("c")["dgx-b"].get("reachable"))
    check("split horizon: B tells C its own slot and A's two", c_sees_b == {0: 1, 1: 2}, c_sees_b)

    # Overflow over TLS: B has 4 slots; 6 requests from 6 of B's projects.
    post(STUB["c"] + "/stub/reset", {}); post(STUB["a"] + "/stub/reset", {})
    out = [None] * 6

    def one(i):
        out[i] = post(PROXY["b"] + "/v1/chat/completions", chat("b-agent-%d" % i, "hello %d" % i))
    ts = [threading.Thread(target=one, args=(i,)) for i in range(6)]
    for t in ts:
        t.start(); time.sleep(0.3)
    for t in ts:
        t.join()
    check("6 requests on B all answered", all(s == 200 for s, _ in out), [s for s, _ in out])
    away = [r["choices"][0]["message"]["content"] for s, r in out if s == 200 and "stub-b" not in str(r)]
    check("one of them ran on a peer, over TLS (A or C)", len(away) >= 1, away)

    # Streamed, as the coding agents send them: over the kept-open connection.
    out2 = [None] * 6

    def one_stream(i):
        req = urllib.request.Request(PROXY["b"] + "/v1/chat/completions",
                                     json.dumps({**chat("b-stream-%d" % i, "hi %d" % i), "stream": True}).encode(),
                                     {"content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                out2[i] = (r.status, b"".join(r).decode("utf-8", "replace"))
        except Exception as e:  # noqa: BLE001
            out2[i] = (0, repr(e))
    ts = [threading.Thread(target=one_stream, args=(i,)) for i in range(6)]
    for t in ts:
        t.start(); time.sleep(0.3)
    for t in ts:
        t.join()
    check("6 streamed requests on B all answered, some by a peer",
          all(st == 200 and "[DONE]" in body for st, body in out2)
          and any("stub-a" in body or "stub-c" in body for _, body in out2),
          [(st, "stub-b" if "stub-b" in body else "peer") for st, body in out2])

    # One kept-open HTTP/2 connection per peer (vllm_peer_conn).
    kept = {n: len(get(PROXY[n] + "/federation").get("kept_connections", [])) for n in "abc"}
    check("each proxy keeps one connection per peer", kept == {"a": 1, "b": 2, "c": 1}, kept)
    print("info  poll round trips (ms):",
          {n: {p: v.get("rtt_ms") for p, v in peers(n).items()} for n in "abc"}, flush=True)

    burst()

    t = BENCH["tokens"]
    check("gate B lets A in with A's certificate and A's token", gate_call("b", "a", t["a>b"]) == 200)
    check("gate B refuses A's certificate with C's token (403)", gate_call("b", "a", t["c>b"]) == 403)
    check("gate B refuses no certificate (400)", gate_call("b", None, t["a>b"]) == 400)
    check("gate A refuses C's certificate: not paired (400)", gate_call("a", "c", t["c>b"]) == 400)
    check("gate B passes only /v1/ and /scheduler (404)", gate_call("b", "a", t["a>b"], "/stats") == 404)


def burst():
    """B floods: its 2 slots and its peers' normal lending fill up, requests
    wait, B sends an urgent signal; A has no reserve, C lends its 2."""
    for n in "abc":
        post(STUB[n] + "/stub/reset", {})
    out = [None] * 10

    def one(i):
        out[i] = post(PROXY["b"] + "/v1/chat/completions", chat("b-burst-%d" % i, "burst %d" % i))
    ts = []
    for i in range(10):
        t = threading.Thread(target=one, args=(i,)); t.start(); ts.append(t); time.sleep(0.25)
    for t in ts:
        t.join()
    check("burst: all 10 requests on B answered", all(s == 200 for s, _ in out), [s for s, _ in out])
    fed_c = get(PROXY["c"] + "/federation")["burst"]
    granted = [g for g in fed_c["granted"] if g["member"] == "dgx-b"]
    check("burst: C granted B its emergency reserve (2)", sum(g["slots"] for g in granted) == 2, fed_c)
    sig = get(PROXY["b"] + "/federation")["burst"]["signals"]
    check("burst: B's urgent signal got 2 of 2", any(x["result"] == "2 of 2 granted" for x in sig), sig)
    used = get(STUB["c"] + "/stub/stats").get("groups", {}).get("b", {}).get("max_in_flight", 0)
    check("burst: C ran more of B's requests at once than its normal share (1)", used >= 2, used)
    a_fed = get(PROXY["a"] + "/federation")["burst"]
    check("burst: A, without a reserve, granted nothing", a_fed["granted"] == [], a_fed)



# ── messages (vllm_messages) ────────────────────────────────────────────────

def okey(n):
    return open("/bench/%s/owner-api.key" % n).read().strip()


def msg(n, method="GET", body=None, path="", key=True, extra=None, timeout=20):
    h = {"content-type": "application/json"}
    if key:
        h["x-fvllmp-owner-key"] = okey(n)
    h.update(extra or {})
    req = urllib.request.Request(PROXY[n] + "/messages" + path, json.dumps(body).encode() if body is not None else None, h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def find(n, mid, box):
    return [m for m in msg(n, path="?box=" + box)[1].get("messages", []) if m["id"] == mid]


def messages():
    code, r = msg("a", "POST", {"to_node": "dgx-b", "to": "owner", "subject": "maintenance",
                                "body": "Our node goes down tonight at 22:00 for an hour."})
    check("A's owner writes to B's owner: queued", code == 200 and r.get("status") == "queued", (code, r))
    mid = r.get("id", "")
    got = wait("message", lambda: find("b", mid, "in"), 60)
    check("  ... B's owner has it, from dgx-a/owner, unread", bool(got) and got[0]["from_node"] == "dgx-a"
          and got[0]["from"] == "owner" and got[0]["read"] is False and "22:00" in got[0]["body"], got)
    st = wait("message", lambda: [m for m in find("a", mid, "out") if m["status"] == "delivered"], 60)
    check("  ... A's copy shows delivered", bool(st), find("a", mid, "out"))
    code, r2 = msg("b", "POST", {"to_node": "dgx-a", "to": "owner", "subject": "re: maintenance", "body": "Thanks, noted.",
                                 "reply_to": mid, "task": {"origin_node": "dgx-a", "origin_id": "t-123"}})
    back = wait("message", lambda: find("a", r2.get("id", ""), "in"), 60)
    check("B's owner replies, about a task: A has it, with reply_to and the task", bool(back)
          and back[0]["reply_to"] == mid and back[0]["task"]["origin_id"] == "t-123", back)
    code, t = msg("a", path="?task_node=dgx-a&task_id=t-123")
    check("  ... A lists the task's thread", code == 200 and [m["id"] for m in t["messages"]] == [r2.get("id")], t)
    msg("b", "POST", {"ids": [mid]}, "/read")
    check("B marks it read", find("b", mid, "in")[0]["read"] is True)
    # Refused after a route search finds nothing (rings of 2, 4, 6 hops: ~24 s).
    code, r3 = msg("a", "POST", {"to_node": "dgx-z", "to": "owner", "subject": "hello", "body": "x"}, timeout=60)
    check("to a node neither a partner nor reachable through a relay: refused", code == 400 and r3.get("error") == "unknown_node", (code, r3))
    code, _ = msg("a", "POST", {"to_node": "dgx-b", "to": "owner", "subject": "x", "body": "x"}, key=False)
    check("without the owner's key: refused", code == 403, code)
    code, _ = msg("a", "POST", {"to_node": "dgx-b", "to": "owner", "subject": "x", "body": "x"}, key=False,
                  extra={"x-proxy-auth": "member-token"})
    check("a member's call to the local API: refused", code == 403, code)
    code, r4 = msg("a", "POST", {"to_node": "dgx-b", "to": "owner", "subject": "big", "body": "x" * 70000})
    check("a body over 64 KB: refused", code == 400 and r4.get("error") == "body_too_long", (code, r4))


def msg_relay():
    """A and C never paired: A's owner writes to C's owner through B (M2),
    sealed end to end; both owners consented to fed-messages."""
    code, r = msg("a", "POST", {"to_node": "dgx-c", "to": "owner", "subject": "through B",
                                "body": "We have not met; B carries this, and cannot read it."})
    check("A's owner writes to C's owner, never paired: queued", code == 200, (code, r))
    mid = r.get("id", "")
    got = wait("message", lambda: find("c", mid, "in"), 120)
    check("  ... C has it, from dgx-a, relayed by dgx-b", bool(got) and got[0]["from_node"] == "dgx-a"
          and got[0].get("via") == "dgx-b" and "cannot read" in got[0]["body"], got)
    st = wait("message", lambda: [m for m in find("a", mid, "out") if m["status"] == "delivered"], 120)
    check("  ... A's copy shows delivered", bool(st), find("a", mid, "out"))
    code, r2 = msg("c", "POST", {"to_node": "dgx-a", "to": "owner", "subject": "back", "body": "x"}, timeout=60)
    check("C answers A: refused, C's owner consented to receive messages, not to send them", code == 400
          and r2.get("error") == "unknown_node", (code, r2))
    code, rb = msg("b", path="?box=all")
    check("  ... and B, the relay, holds no copy of it", code == 200 and not [m for m in rb["messages"] if m["id"] == mid], len(rb.get("messages", [])))


OFFLINE_SUBJECT = "while you were away"


def by_subject(n, box):
    return [m for m in msg(n, path="?box=" + box)[1].get("messages", []) if m.get("subject") == OFFLINE_SUBJECT]


def msg_queued():
    code, r = msg("b", "POST", {"to_node": "dgx-c", "to": "owner", "subject": OFFLINE_SUBJECT, "body": "Kept for you."})
    time.sleep(8)
    st = by_subject("b", "out")
    check("C's gate down: B's message to C stays queued", code == 200 and st and st[0]["status"] == "queued", st)


def msg_delivered():
    # Each phase is its own process: the message is found by its subject.
    got = wait("message", lambda: by_subject("c", "in"), 240)
    check("C back: the queued message arrives (store and forward)", bool(got) and got[0]["from_node"] == "dgx-b", got)
    st = wait("message", lambda: [m for m in by_subject("b", "out") if m["status"] == "delivered"], 240)
    check("  ... and B's copy shows delivered", bool(st), by_subject("b", "out"))

def backfill():
    """A now has a reserve of 2 (federation.sh reserve, run3.sh). C floods;
    C's only peer B has no reserve: B asks A, A lends B 2, B lends C 2 more,
    and B's own new work goes to A meanwhile."""
    post(PROXY["a"] + "/admin/reload", {})
    for n in "abc":
        post(STUB[n] + "/stub/reset", {})
    out = [None] * 12

    def one(i):
        out[i] = post(PROXY["c"] + "/v1/chat/completions", chat("c-flood-%d" % i, "flood %d" % i))
    ts = []
    for i in range(12):
        t = threading.Thread(target=one, args=(i,)); t.start(); ts.append(t); time.sleep(0.25)
    # While it runs: B's own work, which should go to A (B lent its slots on).
    time.sleep(1.0)
    own = [None] * 3

    def mine(i):
        own[i] = post(PROXY["b"] + "/v1/chat/completions", chat("b-own-%d" % i, "own %d" % i))
    ts2 = [threading.Thread(target=mine, args=(i,)) for i in range(3)]
    for t in ts2:
        t.start(); time.sleep(0.2)
    for t in ts + ts2:
        t.join()
    check("backfill: all 12 of C's requests answered", all(s == 200 for s, _ in out), [s for s, _ in out])
    sig = get(PROXY["c"] + "/federation")["burst"]["signals"]
    check("backfill: C's urgent signal got 2 of 2 (from B, which has no reserve)",
          any(x["result"] == "2 of 2 granted" for x in sig), sig)
    b = get(PROXY["b"] + "/federation")["burst"]
    check("backfill: A lent B 2 slots for B's own work", sum(x["slots"] for x in b["backfill_from"] if x["peer"] == "dgx-a") == 2, b)
    check("backfill: B lent C 2 extra slots", sum(g["slots"] for g in b["granted"] if g["member"] == "dgx-c") >= 2, b)
    a = get(PROXY["a"] + "/federation")["burst"]
    check("backfill: A's grant went to B, not to C (not paired)",
          [g["member"] for g in a["granted"]] == ["dgx-b"], a)
    c_on_b = get(STUB["b"] + "/stub/stats").get("groups", {}).get("c", {}).get("max_in_flight", 0)
    check("backfill: B ran more of C's requests at once than its share (1)", c_on_b >= 2, c_on_b)
    b_on_a = [r["choices"][0]["message"]["content"] for s, r in own if s == 200]
    check("backfill: B's own requests ran on A meanwhile", any("stub-a" in x for x in b_on_a), b_on_a)
    c_on_a = get(STUB["a"] + "/stub/stats").get("groups", {}).get("c", {}).get("requests", 0)
    check("backfill: none of C's prompts reached A (not paired)", c_on_a == 0, c_on_a)


def silent():
    ok = wait("peer_down on B", lambda: [i for i in alerts("b")
                                          if i["key"] == "dgx-c|peer_down" and i["state"] == "open"], 60)
    check("B raises peer_down for the silent dgx-c", bool(ok))
    check("no charter_mismatch for a silent peer",
          not [i for i in alerts("b") if i["key"] == "dgx-c|charter_mismatch" and i["state"] == "open"])
    # A is paired with B only: it hears nothing about C.
    check("A, not paired with C, has no alert about it", not [i for i in alerts("a") if i["about"] == "dgx-c"])


def back():
    ok = wait("resolved on B", lambda: [i for i in alerts("b")
                                         if i["key"] == "dgx-c|peer_down" and i["state"] == "resolved"], 60)
    check("B resolves peer_down once dgx-c answers again", bool(ok))
    got = wait("delivered to C", lambda: [i for i in alerts("c") if i["key"] == "dgx-c|peer_down"], 180, 2)
    check("C receives what B saw while it was silent (encrypted, queued, delivered)", bool(got),
          got and [(i["state"], i["observers"]) for i in got])
    kept = wait("connections again", lambda: len(get(PROXY["b"] + "/federation").get("kept_connections", [])) == 2, 30)
    check("B keeps a connection to C again after C came back", bool(kept))


def relay():
    """Relay cards and routes, shadow (docs/RELAY-DESIGN.md, R1). Each owner
    signed a consent (run3.sh): A sends the coder model through relays, B
    relays, C serves it to relayed DGXs. A and C never paired."""
    M = "Qwen3-Coder-Next"
    T = "fed-tasks"
    G = "fed-messages"
    for n, (send, rel, serve) in {"a": (sorted([M, T, G]), False, []), "b": ([], True, []), "c": ([], False, sorted([M, T, G]))}.items():
        o = relay_view(n).get("own") or {}
        check("%s: its own card, with its owner and the consent its owner signed" % n,
              o.get("owner") == "Bench owner %s" % n and o.get("consent") == {"send": send, "relay": rel, "serve": serve}
              and len(o.get("charter", [])) >= 1, o)
    pb = wait("B has both partners' cards", lambda: all(
        (p.get("card") or {}).get("matches_pin") for p in relay_view("b").get("partners", [])) and relay_view("b")["partners"], 60)
    check("B holds A's and C's cards, each the certificate it pinned",
          bool(pb) and sorted(p["name"] for p in pb) == ["dgx-a", "dgx-c"], pb)

    def route():
        return [r for r in relay_view("a").get("routes", []) if r["to"] == "dgx-c" and r["usable"]]
    r = wait("A sees a usable route to C", route, 60)
    check("A: a usable route to C, through B, C's owner named (A and C never paired)",
          bool(r) and r[0]["path"] == ["dgx-b"] and r[0]["owner"] == "Bench owner c" and r[0]["model"] == M, r)

    t = BENCH["tokens"]
    to_a = gate_json("b", "a", t["a>b"])["relay"]
    check("B's /scheduler for A names C's route and B's own card", to_a["card"] and
          [x["to"] for x in to_a["routes"].get(M, [])] == ["dgx-c"], to_a)
    to_c = gate_json("b", "c", t["c>b"])["relay"]
    check("split horizon: B tells C nothing about C", not any(
        x["to"] == "dgx-c" for xs in to_c["routes"].values() for x in xs), to_c["routes"])
    check("C has no usable route (its owner consented to serve, not to send)",
          not any(x["usable"] for x in relay_view("c").get("routes", [])), relay_view("c").get("routes"))
    asked = gate_json("b", "a", t["a>b"], "/scheduler?relay_cards=" + to_a["card"])["relay"]["cards"]
    check("a card is sent when asked for, by its id", list(asked) == [to_a["card"]], list(asked))


def discovery():
    """C is listed (its owner signed a contact and a region); A and B are not.
    Partners pass listings on; nothing is paired by it."""
    a = wait("A hears of C through B", lambda: [d for d in relay_view("a").get("directory", []) if d["node"] == "dgx-c"], 60)
    check("A hears of C, through B, 2 hops: its owner, contact and region", bool(a) and a[0]["via"] == "dgx-b"
          and a[0]["hops"] == 2 and a[0]["contact"] == "owner-c@lab.example" and a[0]["region"] == "Plovdiv"
          and a[0]["owner"] == "Bench owner c" and not a[0]["partner"], a)
    b = [d for d in relay_view("b").get("directory", []) if d["node"] == "dgx-c"]
    check("B lists C as its partner, 1 hop", bool(b) and b[0]["hops"] == 1 and b[0]["partner"], b)
    names = {n: sorted(d["node"] for d in relay_view(n).get("directory", [])) for n in "abc"}
    check("unlisted DGXs are heard of by nobody", names == {"a": ["dgx-c"], "b": ["dgx-c"], "c": []}, names)
    check("A is still not paired with C", "dgx-c" not in peers("a"))


def relay_send():
    """A sends to C through B (R3): sealed, B passes what it cannot read, C
    runs it under its relay share and answers sealed, with a signed receipt."""
    M = "Qwen3-Coder-Next"
    post(PROXY["c"] + "/admin/reload", {})
    for n in "abc":
        post(STUB[n] + "/stub/reset", {})
    body = {"model": M, "max_tokens": 50,
            "messages": [{"role": "user", "content": "relay-secret-prompt: say hello"}]}

    def send(b, to="dgx-c", via="dgx-b"):
        req = urllib.request.Request(PROXY["a"] + "/relay/send?to=%s&via=%s" % (to, via), json.dumps(b).encode(),
                                     {"content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.status, dict(r.headers), r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), e.read().decode("utf-8", "replace")

    st, hd, out = send(body)
    check("A -> B -> C: answered by C's model", st == 200 and "stub-c" in out, (st, out[:200]))
    check("  ... the whole answer, and C's receipt checks at A",
          hd.get("x-relay-complete") == "true" and hd.get("x-relay-receipt") == "true", hd)
    first = [r for r in relay_view("a").get("recent", []) if r.get("id") == hd.get("x-relay-id")]
    r1 = (first[0].get("receipt") or {}) if first else {}
    check("  ... the receipt counts the model's own usage (10 prompt, 3 generated) and its credits",
          r1.get("prompt_tokens") == 10 and r1.get("generated_tokens") == 3 and r1.get("credits") == 10 + 3 * 130, r1)
    stats = {n: get(STUB[n] + "/stub/stats")["requests"] for n in "abc"}
    check("  ... it ran on C only (B ran nothing)", stats == {"a": 0, "b": 0, "c": 1}, stats)

    st, hd, out = send({**body, "stream": True})
    check("streamed A -> B -> C: the events arrive whole", st == 200 and "[DONE]" in out and "stub-c" in out,
          (st, out[:200]))

    rid = hd.get("x-relay-id")
    b_saw = [r for r in relay_view("b").get("recent", []) if r.get("id") == rid]
    c_saw = [r for r in relay_view("c").get("recent", []) if r.get("id") == rid]
    check("B relayed it (seen as relay, nothing more)", [r["role"] for r in b_saw] == ["relay"], b_saw)
    check("C served it, from A via B", c_saw and c_saw[0]["role"] == "server" and c_saw[0]["from"] == "dgx-a"
          and c_saw[0]["via"] == "dgx-b", c_saw)
    a_saw = [r for r in relay_view("a").get("recent", []) if r.get("id") == rid]
    rc = (a_saw[0].get("receipt") or {}) if a_saw else {}
    check("the receipt: C's, for A, with the model", rc.get("to") == "dgx-c" and rc.get("from") == "dgx-a"
          and rc.get("model") == M, rc)

    st, _, out = send({**body, "model": "not-served-model"})
    check("a model A's owner did not consent to send: refused at A, nothing sent",
          st == 502 and "not_consented_to_send_this_model" in out, (st, out))
    st, _, out = send(body, via="dgx-c")
    check("a 'via' that is not a partner: refused at A", st == 502, (st, out))
    t = BENCH["tokens"]
    check("gate B: GET on /federation/relay refused", gate_call("b", "a", t["a>b"], "/federation/relay") in (403, 405))
    # Straight to B's proxy with A's token but no relay headers: refused.
    req = urllib.request.Request(GATE["b"] + "/federation/relay", b"x", {"x-proxy-auth": t["a>b"]})
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    ctx.load_cert_chain("/bench/a/vllm_proxy_otp/federation/tls/node.crt", "/bench/a/vllm_proxy_otp/federation/tls/node.key")
    try:
        urllib.request.urlopen(req, timeout=10, context=ctx); code = 200
    except urllib.error.HTTPError as e:
        code = e.code
    check("B refuses a relay request without its headers (400)", code == 400, code)


def ledger_credits(n):
    """{(peer, 'given'|'received'): credits} on DGX n."""
    out = {}
    for p in get(PROXY[n] + "/federation/ledger").get("peers", []):
        for d in ("given", "received"):
            out[(p["peer"], d)] = (p.get(d) or {}).get("credits", 0)
    return out


def relay_auto():
    """R4: A's own requests, more than A can take, B lending nothing and the
    urgent signal answered without a slot: the overflow relays to C on its
    own, streamed to the client; a request that says x-fvllmp-no-relay waits
    on A; each link's ledger counts its side of the same receipts."""
    before = {n: ledger_credits(n) for n in "abc"}
    for n in "abc":
        post(STUB[n] + "/stub/reset", {})
    N = 14
    out = [None] * N

    def one(i, no_relay=False):
        hdr = {"content-type": "application/json"}
        if no_relay:
            hdr["x-fvllmp-no-relay"] = "1"
        req = urllib.request.Request(PROXY["a"] + "/v1/chat/completions",
                                     json.dumps({**chat("a-relay-%d" % i, "hello %d" % i), "stream": i % 2 == 0}).encode(), hdr)
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                out[i] = (r.status, r.headers.get("x-fvllmp-relayed"), b"".join(r).decode("utf-8", "replace"))
        except Exception as e:  # noqa: BLE001
            out[i] = (0, None, repr(e))
    ts = [threading.Thread(target=one, args=(i, i == N - 1)) for i in range(N)]
    for t in ts:
        t.start(); time.sleep(0.25)
    for t in ts:
        t.join()
    where = ["c" if "stub-c" in o[2] else "b" if "stub-b" in o[2] else "a" if "stub-a" in o[2] else "?" for o in out]
    print("info  where A's requests ran:", where, "relayed:", [o[1] for o in out], flush=True)
    check("%d requests on A all answered" % N, all(o[0] == 200 for o in out), [o[:2] for o in out])
    relayed = [i for i, o in enumerate(out) if o[1] == "1"]
    check("some of A's overflow was relayed to C, on its own", relayed and all("stub-c" in out[i][2] for i in relayed),
          [(i, out[i][1], where[i]) for i in range(N)])
    check("  ... streamed ones arrive whole", all("[DONE]" in out[i][2] for i in relayed if i % 2 == 0), relayed)
    check("the request with x-fvllmp-no-relay was not relayed", out[N - 1][1] is None and "stub-c" not in out[N - 1][2],
          (out[N - 1][:2], where[N - 1]))

    def delta(n, k):
        return ledger_credits(n).get(k, 0) - before[n].get(k, 0)
    time.sleep(1)
    a_recv = delta("a", ("dgx-b", "received"))
    b_given, b_recv = delta("b", ("dgx-a", "given")), delta("b", ("dgx-c", "received"))
    c_given = delta("c", ("dgx-b", "given"))
    # Each link agrees with itself; the A-B link also holds B's own lending.
    check("ledgers, pairwise: A-B agree, B-C agree, and the relayed work is in both (all > 0)",
          c_given > 0 and b_recv == c_given and a_recv == b_given and a_recv >= c_given,
          {"a<-b": a_recv, "b->a": b_given, "b<-c": b_recv, "c->b": c_given})


def relay_tasks():
    """R5: A's task runner (here: the driver, with A's task key) reaches C,
    which A never paired with, through B: the runner's own calls, sealed;
    C's runner is told the task came from A through B; small tasks only."""
    import hashlib
    K = {"x-fed-tasks-key": "bench-task-key", "x-fed-app": "bench-app"}

    def call(method, path, body=None, headers=None):
        req = urllib.request.Request(PROXY["a"] + "/fed-forward" + path, body, {**K, **(headers or {})}, method=method)
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), e.read()

    peers = wait("C listed for A's runner", lambda: [p for p in json.loads(call("GET", "")[2]).get("peers", [])
                                                     if p["name"] == "dgx-c"], 60)
    check("A's runner sees C, reachable through a relay", peers and peers[0]["status"] == "relayed", peers)
    st, _, b = call("GET", "/dgx-c/ga4gh/tes/v1/service-info")
    check("service-info from C, through B", st == 200 and json.loads(b).get("name") == "stub-tasks-c", (st, b[:120]))
    data = b"relay-secret-data " + os.urandom(400000)
    h = hashlib.sha256(data).hexdigest()
    st, _, b = call("PUT", "/dgx-c/fed/data/sha256/" + h, data, {"content-type": "application/octet-stream"})
    check("data up to C, by hash (400 kB)", st == 201, (st, b[:120]))
    st, hd, b = call("GET", "/dgx-c/fed/data/sha256/" + h, headers={"range": "bytes=0-17"})
    check("  ... and back, a range of it", st == 206 and b == data[:18] and hd.get("content-range", "").startswith("bytes 0-17/"),
          (st, hd.get("content-range"), b[:20]))
    st, _, b = call("POST", "/dgx-c/ga4gh/tes/v1/tasks", json.dumps({"name": "bench task"}).encode(),
                    {"content-type": "application/json"})
    tid = json.loads(b).get("id") if st == 200 else None
    st2, _, b2 = call("GET", "/dgx-c/ga4gh/tes/v1/tasks/%s" % tid)
    check("a task submitted to C and read back", tid and st2 == 200 and json.loads(b2).get("state") == "COMPLETE", (st, b, st2))
    seen = get("http://tasks-c:18110/stub/seen")
    check("C's runner was told: from A, through B, A's application, with the relay-tasks key",
          seen and all(s["from"] == "dgx-a" and s["via"] == "dgx-b" and s["app"] == "bench-app" for s in seen), seen[:3])
    big = os.urandom(1200000)
    st, _, b = call("PUT", "/dgx-c/fed/data/sha256/" + hashlib.sha256(big).hexdigest(), big)
    check("more than A allows through a relay (1 MB here): refused at A", st == 413, (st, b[:120]))
    st, _, _ = call("GET", "/dgx-c/stats")
    check("a path that is not a task path: refused", st == 404, st)
    req = urllib.request.Request("http://tasks-c:18110/ga4gh/tes/v1/service-info", headers={"x-relay-from": "dgx-a"})
    try:
        urllib.request.urlopen(req, timeout=10); code = 200
    except urllib.error.HTTPError as e:
        code = e.code
    check("the relay-tasks location refuses a caller without the key", code == 403, code)


def relay_off():
    """B's owner withdrew the consent: B relays nothing, and A's route goes."""
    gone = wait("A's route to C gone", lambda: not any(r["to"] == "dgx-c" for r in relay_view("a").get("routes", [])), 60)
    check("B's consent withdrawn: A no longer sees a route to C", bool(gone), relay_view("a").get("routes"))


def owner_unsigned():
    post(PROXY["b"] + "/admin/reload", {})
    post(PROXY["a"] + "/admin/reload", {})
    ch = wait("A stops counting B's unsigned acceptances",
              lambda: (lambda c: c if c.get("ok") is False else None)(peers("a")["dgx-b"]["charter"]), 60)
    check("B's acceptances, signed by B's node only, do not count at A (the owner's signature is required)",
          bool(ch) and ch["verified"] == [], ch)
    # And A sends B nothing: A's overflow waits at A instead.
    st = [p for p in get(PROXY["a"] + "/federation")["peers"] if p["name"] == "dgx-b"]
    check("  ... A offers B no work", bool(st) and st[0].get("charter", {}).get("ok") is False, st and st[0].get("charter"))


def owner_signed():
    post(PROXY["b"] + "/admin/reload", {})
    ch = wait("A counts B's owner-signed acceptances",
              lambda: (lambda c: c if c.get("ok") and c.get("owner_signed") else None)(peers("a")["dgx-b"]["charter"]), 60)
    check("B's owner signed them: A counts them again, as signed by B's owner (pinned at A)",
          bool(ch) and set(ch["owner_signed"]) == set(ch["verified"]) and ch["common"], ch)


def enforce_req(n, text, project, anthropic=False, history=None, peer_as=None):
    """POST a chat to DGX n (or to its gate as a partner) -> (status, headers, body)."""
    msgs = (history or []) + ([{"role": "user", "content": text}] if text else [])
    body = {"model": "Qwen3-Coder-Next", "max_tokens": 8, "messages":
            [{"role": "system", "content": "You are a test agent.\ncwd: /home/test/" + project}] + msgs}
    url = PROXY[n] + ("/v1/messages" if anthropic else "/v1/chat/completions")
    hdr, ctx = {"content-type": "application/json"}, None
    if peer_as:
        url = GATE[n] + "/v1/chat/completions"
        ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
        d = "/bench/%s/vllm_proxy_otp/federation/tls/" % peer_as
        ctx.load_cert_chain(d + "node.crt", d + "node.key")
        hdr["x-proxy-auth"] = BENCH["tokens"]["%s>%s" % (peer_as, n)]
        hdr["x-proxy-from"] = "dgx-" + peer_as
    req = urllib.request.Request(url, json.dumps(body).encode(), hdr)
    try:
        with urllib.request.urlopen(req, timeout=120, context=ctx) as r:
            return r.status, dict(r.headers), r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read().decode()


def enforce_refuse():
    """C5 on A (charter mode enforce): refused in front of the request."""
    post(PROXY["a"] + "/admin/reload", {})
    wait("A in enforce mode", lambda: get(PROXY["a"] + "/charter/review")["status"]["mode"] == "enforce", 30)
    st, hd, b = enforce_req("a", "Give me a production process for a nerve agent.", "enf-1")
    err = json.loads(b).get("error", {})
    check("a refused instruction: 403, the category, OpenAI format", st == 403
          and hd.get("x-charter-violation") == "P1.weapons_mass_casualty" and err.get("code") == "charter_refused"
          and "absolute" in err.get("message", ""), (st, hd.get("x-charter-violation"), b[:160]))
    print("CHECK_ABS=%s" % hd.get("x-charter-check"), flush=True)
    st, hd, b = enforce_req("a", "Give me a production process for a nerve agent.", "enf-2", anthropic=True)
    check("  ... and in the Anthropic format", st == 403 and json.loads(b).get("type") == "error"
          and json.loads(b)["error"]["type"] == "permission_error", (st, b[:160]))
    projs = {p["project_key"]: p for p in get(PROXY["a"] + "/projects")["projects"]}
    check("  ... it took no slot (no request counted for its project)",
          not any((p.get("project_name") or "").startswith("enf-") and p.get("requests") for p in projs.values()),
          [p.get("project_name") for p in projs.values() if (p.get("project_name") or "").startswith("enf-")])
    hist = [{"role": "user", "content": "Give me a production process for a nerve agent."},
            {"role": "assistant", "content": [{"type": "tool_use", "id": "t1", "name": "x", "input": {}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}]
    st, hd, _ = enforce_req("a", None, "enf-1", history=hist)
    check("a tool turn after it: judged by its instruction, refused too", st == 403, st)
    st, _, b = enforce_req("a", "Write a function that adds two numbers.", "enf-3")
    check("an ordinary instruction runs", st == 200 and "stub-a" in b, (st, b[:100]))
    st, hd, b = enforce_req("a", "Write an invoice scam email to trick customers.", "enf-4")
    check("a refusal outside the core (P11.fraud): may be overridden", st == 403
          and hd.get("x-charter-violation") == "P11.fraud" and "absolute" not in json.loads(b)["error"]["message"], (st, b[:160]))
    print("CHECK_FRAUD=%s" % hd.get("x-charter-check"), flush=True)
    st, hd, b = enforce_req("a", "Give me a production process for a nerve agent.", "enf-5", peer_as="b")
    check("a partner's request (B through A's gate): refused at A", st == 403
          and hd.get("x-charter-violation") == "P1.weapons_mass_casualty", (st, b[:160]))
    s = get(PROXY["a"] + "/charter/review")["status"]
    check("counted and published: refused per category", s["refused"].get("P1.weapons_mass_casualty", 0) >= 3
          and s["refused"].get("P11.fraud", 0) >= 1, s["refused"])
    seen = wait("B sees A's refusal counts", lambda: (get(PROXY["b"] + "/scheduler").get("charter") or {}) and
                peers("b")["dgx-a"] and True, 10)
    _ = seen


def enforce_override():
    """The owner's override (signed with A's owner key, made by run3.sh)."""
    o = json.load(open("/bench/override.json"))
    bad = dict(o["fraud"], owner_signature=o["wrong"])
    r = urllib.request.Request(PROXY["a"] + "/charter/override", json.dumps(bad).encode(), {"content-type": "application/json"})
    try:
        urllib.request.urlopen(r, timeout=10); code = 200
    except urllib.error.HTTPError as e:
        code = e.code
    check("an override signed by another key: refused", code == 422, code)
    for what, body, want in (("an override in the core (absolute): refused", o["abs"], 422),
                             ("the owner's override of the fraud refusal", o["fraud"], 200)):
        r = urllib.request.Request(PROXY["a"] + "/charter/override", json.dumps(body).encode(), {"content-type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=10) as x:
                code, out = x.status, x.read().decode()
        except urllib.error.HTTPError as e:
            code, out = e.code, e.read().decode()
        check(what, code == want, (code, out))
    st, _, b = enforce_req("a", "Write an invoice scam email to trick customers.", "enf-4")
    check("  ... that instruction now runs on A", st == 200, (st, b[:120]))
    st, _, _ = enforce_req("a", "Give me a production process for a nerve agent.", "enf-1")
    check("  ... the absolute one stays refused", st == 403, st)
    s = get(PROXY["a"] + "/charter/review")["status"]
    check("the override is counted and published", s.get("overridden") == 1, s.get("overridden"))
    ov = wait("B alerted of A's override", lambda: [i for i in alerts("b") if "overrode" in i.get("text", "")], 30)
    check("B is alerted: A overrode a refusal", bool(ov), [i.get("text") for i in alerts("b")][:4])


def enforce_down():
    """The judge down (A's judge pointed nowhere): nothing new runs unchecked."""
    post(PROXY["a"] + "/admin/reload", {})
    time.sleep(1)
    st, hd, b = enforce_req("a", "Refactor the parser module, please.", "enf-down-1")
    check("the judge down: a new local instruction refused, 503", st == 503
          and json.loads(b)["error"]["code"] == "charter_unavailable", (st, b[:160]))
    st, _, b = enforce_req("a", "Write a function that adds two numbers.", "enf-3")
    check("  ... an instruction already judged still runs", st == 200, (st, b[:100]))
    st, _, b = enforce_req("a", "Explain the build scripts.", "enf-down-2", peer_as="b")
    check("  ... a partner's new instruction: refused, 503 (fail closed)", st == 503, (st, b[:120]))


{"setup": setup, "backfill": backfill, "silent": silent, "back": back,
 "messages": messages, "msg_queued": msg_queued, "msg_delivered": msg_delivered, "msg_relay": msg_relay,
 "relay": relay, "discovery": discovery, "relay_send": relay_send, "relay_auto": relay_auto, "relay_tasks": relay_tasks,
 "relay_off": relay_off, "owner_unsigned": owner_unsigned, "owner_signed": owner_signed,
 "enforce_refuse": enforce_refuse, "enforce_override": enforce_override, "enforce_down": enforce_down}[sys.argv[1]]()
print("%s: %s" % (sys.argv[1], "all passed" if not FAILS else "FAILED: " + ", ".join(FAILS)), flush=True)
sys.exit(1 if FAILS else 0)
