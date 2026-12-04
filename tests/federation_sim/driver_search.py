"""Checks for the route-search bench (run_search.sh): a chain A - B - C - D,
the hop limit 2, so A's adverts reach C through B but not D. A finds D by a
route search (vllm_route_search) and a message goes through B and C."""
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


def okey(n):
    return open("/bench/%s/owner-api.key" % n).read().strip()


def api(n, method="GET", path="", body=None, timeout=60):
    req = urllib.request.Request(PROXY[n] + "/messages" + path, json.dumps(body).encode() if body is not None else None,
                                 {"content-type": "application/json", "x-fvllmp-owner-key": okey(n)}, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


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


def search():
    # The route tables have settled when A sees C through B.
    time.sleep(20)
    t0 = time.time()
    code, r = api("a", path="/find?node=dgx-d")
    found = r.get("found", [])
    print("info  find dgx-d took %.1f s: %s" % (time.time() - t0, found), flush=True)
    check("A finds D (beyond the hop limit) by its node name", code == 200 and found
          and found[0]["route"] == ["dgx-a", "dgx-b", "dgx-c", "dgx-d"] and found[0]["how"] == "searched", (code, r))
    sha = json.load(open("/bench/d/vllm_proxy_otp/federation/owner/owner.json"))["owner_sha256"]
    code, r = api("a", path="/find?owner=" + sha)
    check("A finds D's owner by the owner key's fingerprint", code == 200 and r.get("found")
          and r["found"][0]["node"] == "dgx-d" and r["found"][0]["owner"] == "Bench owner d", (code, r))
    code, r = api("a", "POST", body={"to_node": "dgx-d", "to": "owner", "subject": "found you",
                                      "body": "A searched for D and writes through B and C."})
    check("A writes to D: queued", code == 200, (code, r))
    mid = r.get("id", "")
    got = wait(lambda: [m for m in api("d", path="?box=in")[1]["messages"] if m["id"] == mid], 90)
    check("  ... D has it, from dgx-a, brought by dgx-c", bool(got) and got[0]["from_node"] == "dgx-a"
          and got[0].get("via") == "dgx-c", got)
    st = wait(lambda: [m for m in api("a", path="?box=out")[1]["messages"] if m["id"] == mid and m["status"] == "delivered"], 90)
    check("  ... A's copy shows delivered", bool(st))
    for n in "bc":
        code, r = api(n, path="?box=all")
        check("  ... %s, a relay, holds no copy" % n.upper(), code == 200 and not [m for m in r["messages"] if m["id"] == mid])
    code, r = api("a", path="/find?node=dgx-c")
    check("C, whose owner consented to relay but not to receive messages, is not found", code == 200 and r.get("found") == [], r)
    t0 = time.time()
    code, r = api("a", path="/find?node=dgx-nowhere")
    check("a node that does not exist: nothing found (all three rings: %.0f s)" % (time.time() - t0),
          code == 200 and r.get("found") == [], r)
    code, r = api("a", "POST", body={"to_node": "dgx-nowhere", "to": "owner", "subject": "x", "body": "x"})
    check("  ... a message to it is refused", code == 400 and r.get("error") == "unknown_node", (code, r))


{"search": search}[sys.argv[1]]()
print("%s: %s" % (sys.argv[1], "all passed" if not FAILS else "FAILED: " + ", ".join(FAILS)), flush=True)
sys.exit(1 if FAILS else 0)
