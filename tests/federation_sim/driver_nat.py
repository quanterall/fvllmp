"""Checks for the NAT bench (run_nat.sh): B behind NAT, A cannot reach it;
B's callback channel to A carries A's overflow to B."""
import json
import sys
import threading
import time
import urllib.error
import urllib.request

PROXY = {n: "http://proxy-%s:8002" % n for n in "ab"}
STUB = {n: "http://stub-%s:8001" % n for n in "ab"}
FAILS = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + ("  [%s]" % (detail,) if detail != "" else ""), flush=True)
    if not ok:
        FAILS.append(name)


def get(url):
    return json.load(urllib.request.urlopen(url, timeout=10))


def post(url, body):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return r.status


def wait(fn, timeout=90):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            v = fn()
            if v:
                return v
        except Exception:  # noqa: BLE001
            pass
        time.sleep(1)
    return None


def ledger(n):
    return {(p["peer"], d): (p.get(d) or {}).get("credits", 0)
            for p in get(PROXY[n] + "/federation/ledger").get("peers", []) for d in ("given", "received")}


def nat():
    st = wait(lambda: [p for p in get(PROXY["a"] + "/federation")["peers"] if p["name"] == "dgx-b" and p["status"] != "unreachable"])
    check("A sees B (behind NAT) through its channel: its status and its offer", bool(st) and st[0].get("offers", {}).get("Qwen3-Coder-Next", 0) >= 1, st)
    try:
        urllib.request.urlopen("https://gate-b:8402/scheduler", timeout=5); reach = True
    except Exception:  # noqa: BLE001
        reach = False
    check("B's gate cannot be reached (behind NAT)", not reach)
    before = {n: ledger(n) for n in "ab"}
    for n in "ab":
        post(STUB[n] + "/stub/reset", {})
    out = [None] * 12

    def one(i):
        body = {"model": "Qwen3-Coder-Next", "max_tokens": 8, "stream": i % 2 == 0, "messages": [
            {"role": "system", "content": "You are a test agent.\ncwd: /home/test/nat-%d" % i},
            {"role": "user", "content": "hello %d" % i}]}
        req = urllib.request.Request(PROXY["a"] + "/v1/chat/completions", json.dumps(body).encode(),
                                     {"content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                out[i] = (r.status, b"".join(r).decode("utf-8", "replace"))
        except Exception as e:  # noqa: BLE001
            out[i] = (0, repr(e))
    ts = [threading.Thread(target=one, args=(i,)) for i in range(12)]
    for t in ts:
        t.start(); time.sleep(0.15)
    for t in ts:
        t.join()
    where = ["b" if "stub-b" in o[1] else "a" if "stub-a" in o[1] else "?" for o in out]
    print("info  where A's requests ran:", where, flush=True)
    check("all answered", all(o[0] == 200 for o in out), [o[0] for o in out])
    check("some of A's overflow ran on B, over B's channel", "b" in where, where)
    sb = [i for i in range(12) if i % 2 == 0 and where[i] == "b"]
    check("  ... a streamed one too, arriving whole", sb and all("[DONE]" in out[i][1] for i in sb), where)
    time.sleep(1)
    after = {n: ledger(n) for n in "ab"}
    ab = after["a"].get(("dgx-b", "received"), 0) - before["a"].get(("dgx-b", "received"), 0)
    ba = after["b"].get(("dgx-a", "given"), 0) - before["b"].get(("dgx-a", "given"), 0)
    check("the ledger, both sides: A received from B what B gave A", ab > 0 and ab == ba, {"a<-b": ab, "b->a": ba})


{"nat": nat}[sys.argv[1]]()
print("%s: %s" % (sys.argv[1], "all passed" if not FAILS else "FAILED: " + ", ".join(FAILS)), flush=True)
sys.exit(1 if FAILS else 0)
