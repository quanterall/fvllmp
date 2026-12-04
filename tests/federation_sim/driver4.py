"""Checks for the four-DGX relay chain (run4.sh): A - B - C - D, hop limit 3.
A reaches D, which it never paired with, through two relays."""
import json
import sys
import time
import urllib.error
import urllib.request

PROXY = {n: "http://proxy-%s:8002" % n for n in "abcd"}
FAILS = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + ("  [%s]" % (detail,) if detail != "" else ""), flush=True)
    if not ok:
        FAILS.append(name)


def get(url):
    return json.load(urllib.request.urlopen(url, timeout=10))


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


def relay2():
    M = "Qwen3-Coder-Next"
    r = wait(lambda: [x for x in get(PROXY["a"] + "/federation")["relay"]["routes"]
                      if x["to"] == "dgx-d" and x["usable"]])
    check("A sees D through B and C, usable", bool(r) and r[0]["path"] == ["dgx-b", "dgx-c"], r)
    before = {n: ledger(n) for n in "abcd"}
    body = {"model": M, "max_tokens": 8, "messages": [{"role": "user", "content": "say hello"}]}
    req = urllib.request.Request(PROXY["a"] + "/relay/send?to=dgx-d&via=dgx-b", json.dumps(body).encode(),
                                 {"content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as x:
            st, hd, out = x.status, dict(x.headers), x.read().decode()
    except urllib.error.HTTPError as e:
        st, hd, out = e.code, dict(e.headers), e.read().decode()
    check("A -> B -> C -> D: answered by D", st == 200 and "stub-d" in out, (st, out[:160]))
    check("  ... D's receipt checks at A", hd.get("x-relay-receipt") == "true", hd.get("x-relay-receipt"))
    rid = hd.get("x-relay-id")
    roles = {n: [x["role"] for x in get(PROXY[n] + "/federation")["relay"].get("recent", []) if x.get("id") == rid] for n in "bcd"}
    check("B and C relayed it, D served it", roles == {"b": ["relay"], "c": ["relay"], "d": ["server"]}, roles)
    time.sleep(1)
    after = {n: ledger(n) for n in "abcd"}
    d = lambda n, k: after[n].get(k, 0) - before[n].get(k, 0)
    links = {"a<-b": d("a", ("dgx-b", "received")), "b->a": d("b", ("dgx-a", "given")),
             "b<-c": d("b", ("dgx-c", "received")), "c->b": d("c", ("dgx-b", "given")),
             "c<-d": d("c", ("dgx-d", "received")), "d->c": d("d", ("dgx-c", "given"))}
    check("each link's ledger, both sides, the same credits (>0)", len(set(links.values())) == 1 and links["a<-b"] > 0, links)


{"relay2": relay2}[sys.argv[1]]()
print("%s: %s" % (sys.argv[1], "all passed" if not FAILS else "FAILED: " + ", ".join(FAILS)), flush=True)
sys.exit(1 if FAILS else 0)
