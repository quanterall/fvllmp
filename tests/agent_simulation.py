#!/usr/bin/env python3
"""agent_simulation.py — simulate 1 Hermes + 5 Claude Code agents against
the live stack, then report what every component actually did.

WHAT THIS PROVES, AND WHAT IT DOESN'T
    It drives real traffic through pearl-erl's /v1/chat/completions (the
    same transport Hermes Agent uses) and then reads each component's own
    counters. It proves routing, storage and recall genuinely happened.
    It does NOT judge answer quality — the model's text is not scored.

THE CENTRAL MEASUREMENT is the round-1 vs round-2 augmentation rate.
Round 1 runs against whatever memory already exists; round 2 asks each
agent a question whose answer was established in round 1. If memory works
end to end, round 2's augmentation rate must be materially higher than
round 1's. A suite that only checked "did the request return 200" would
pass just as happily against the stub backends this stack used to have,
which is exactly the failure mode worth guarding against.

Each agent gets its own working directory, so each derives a DISTINCT
project_key. That is deliberate: a regression in project_key derivation
collapses every agent onto one key, which this suite surfaces directly as
a "distinct project keys" count rather than as a mysterious recall
problem.

Usage:
    python3 tests/agent_simulation.py [--rounds 2] [--out report.json]
"""

import argparse
import hashlib
import json
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed

# Endpoints default to loopback for the normal case — running this from a
# shell on the host. They are overridable because 127.0.0.1 means something
# different depending on where the process lives: inside a container it is
# THAT container, not the host, so the same script run from the dashboard
# would find every service "down". (This is the identical trap that left
# vllm_proxy's trajrag_host pointing at 127.0.0.1 with nothing behind it.)
# The dashboard sets these to stack-net service names.
import os as _os

from fvllmp_auth import pearl_headers

PEARL = _os.environ.get("SIM_PEARL_URL", "http://127.0.0.1:8500")
HMP = _os.environ.get("SIM_HMP_URL", "http://127.0.0.1:9000")
MEM0 = _os.environ.get("SIM_MEM0_URL", "http://127.0.0.1:9100")
LETTA = _os.environ.get("SIM_LETTA_URL", "http://127.0.0.1:9103")
LIGHTRAG = _os.environ.get("SIM_LIGHTRAG_URL", "http://127.0.0.1:9104")
GRAPHITI = _os.environ.get("SIM_GRAPHITI_URL", "http://127.0.0.1:9105")
CODEBASE = _os.environ.get("SIM_CODEBASE_URL", "http://127.0.0.1:9106")
TRAJRAG = _os.environ.get("SIM_TRAJRAG_URL", "http://127.0.0.1:7890")

MAX_TOKENS = 48
REQUEST_TIMEOUT = 180
# vllm_proxy admits a small number of concurrent generations by design
# (max_vllm_concurrent). Firing more than that in parallel measures its
# queue, not the memory stack, so keep the pool close to what it admits.
WORKERS = 4

_print_lock = threading.Lock()


def log(msg):
    with _print_lock:
        print(msg, flush=True)


def http_json(url, payload=None, timeout=15, method=None):
    data = json.dumps(payload).encode() if payload is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    if url.startswith(PEARL):
        headers.update(pearl_headers())
    req = urllib.request.Request(
        url, data=data,
        headers=headers,
        method=method or ("POST" if data else "GET"),
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode())
    except (urllib.error.URLError, ValueError, OSError) as e:
        return {"_error": str(e)}


# ── Agents ────────────────────────────────────────────────────────────────
# Prompts are written so the semantic router has to actually separate
# them: PM-shaped work, implementation-shaped work, and stated user facts
# are the three routes configured in pearl's sys.config.

AGENTS = [
    {
        "name": "hermes-pm",
        "kind": "hermes",
        "cwd": "/fvllmp-sim/sim-payroll",
        "round1": [
            "Plan the next sprint and prioritise the billing epic backlog",
            "Summarise project status and outstanding risks for the payments platform",
            "Remember that our release cutoff is always the last Thursday of the month",
        ],
        "round2": [
            "What did we decide about the billing epic priorities?",
            "What are the outstanding risks I mentioned for the payments platform?",
            "When is our release cutoff?",
        ],
    },
    {
        "name": "claude-auth",
        "kind": "claude_code",
        "cwd": "/fvllmp-sim/sim-auth-service",
        "round1": [
            "Fix the token refresh bug in the auth middleware",
            "Add unit tests for the session expiry path",
            "Remember that this service must stay on Erlang/OTP 26",
        ],
        "round2": [
            "What was the token refresh bug we fixed?",
            "Which OTP version is this service pinned to?",
            "Refactor the session expiry code we tested earlier",
        ],
    },
    {
        "name": "claude-billing",
        "kind": "claude_code",
        "cwd": "/fvllmp-sim/sim-billing-api",
        "round1": [
            "Debug why the reconciliation job times out after 30 minutes",
            "Optimise the ledger query that scans the whole table",
            "Remember we use Postgres 15 with a connection pool max of 40",
        ],
        "round2": [
            "What did we find out about the reconciliation timeout?",
            "What is our connection pool limit?",
            "Review the ledger query optimisation from before",
        ],
    },
    {
        "name": "claude-frontend",
        "kind": "claude_code",
        "cwd": "/fvllmp-sim/sim-web-ui",
        "round1": [
            "Implement the new login form validation",
            "Fix the CDN cache invalidation after a hotfix deploy",
            "Remember the frontend is Svelte served by nginx on port 3000",
        ],
        "round2": [
            "How is the frontend served and on which port?",
            "What did we do about CDN cache invalidation?",
            "Add error handling to the login form validation",
        ],
    },
    {
        "name": "claude-ingest",
        "kind": "claude_code",
        "cwd": "/fvllmp-sim/sim-ingest-pipeline",
        "round1": [
            "Fix the batch writer that drops records under backpressure",
            "Write tests for the retry logic in the ingest worker",
            "Remember that ingest must never lose a record, at-least-once is required",
        ],
        "round2": [
            "What is our delivery guarantee requirement for ingest?",
            "What was wrong with the batch writer?",
            "Refactor the retry logic we wrote tests for",
        ],
    },
    {
        "name": "claude-infra",
        "kind": "claude_code",
        "cwd": "/fvllmp-sim/sim-infra-tooling",
        "round1": [
            "Fix the deploy script that fails when the image tag is missing",
            "Add a health check to the container startup sequence",
            "Remember that we deploy with rebar3 releases, never with mix",
        ],
        "round2": [
            "Which build tool do we use for releases?",
            "What was broken in the deploy script?",
            "Improve the container health check we added",
        ],
    },
]


# ── Component snapshots ───────────────────────────────────────────────────

def snapshot():
    """Read every component's own counters. Never raises — a component
    being down must degrade the report, not abort the run."""
    mem0 = http_json(MEM0 + "/api/memory/stats")
    letta = http_json(LETTA + "/api/memory/stats")
    lr = http_json(LIGHTRAG + "/api/documents/stats")
    gr = http_json(GRAPHITI + "/api/stats")
    cb = http_json(CODEBASE + "/api/stats")
    tr = http_json(TRAJRAG + "/api/stats")
    hmp = http_json(HMP + "/health")
    pearl = http_json(PEARL + "/stats")
    return {
        "task_memory_records": hmp.get("task_memory_records", 0),
        "mem0_facts": mem0.get("total", 0),
        "mem0_users": len(mem0.get("users", []) or []),
        "letta_turns": letta.get("total", 0),
        "lightrag_chunks": lr.get("chunks", 0),
        "graphiti_entities": gr.get("entities", 0),
        "graphiti_relationships": gr.get("relationships", 0),
        "codebase_chunks": cb.get("chunks", 0),
        "trajrag_steps": tr.get("steps", 0),
        "pearl_stats": {k: v for k, v in pearl.items() if not k.startswith("_")},
    }


def health_report():
    checks = {
        "pearl-erl": PEARL + "/health",
        "hybrid-memory-proxy": HMP + "/health",
        "mem0": MEM0 + "/health",
        "letta": LETTA + "/health",
        "lightrag": LIGHTRAG + "/health",
        "graphiti": GRAPHITI + "/health",
        "codebase-memory": CODEBASE + "/health",
        "trajrag": TRAJRAG + "/health",
    }
    out = {}
    for name, url in checks.items():
        r = http_json(url, timeout=8)
        out[name] = "down" if "_error" in r else r.get("status", "unknown")
    return out


# ── Traffic ───────────────────────────────────────────────────────────────

def send(agent, prompt, round_no):
    body = {
        "messages": [
            {"role": "system",
             # "cwd:" on its own line is what pearl derives the project
             # key from, so cleanup() can compute the same key.
             "content": "You are the %s agent.\ncwd: %s"
                        % (agent["kind"], agent["cwd"])},
            {"role": "user", "content": prompt},
        ],
        "max_tokens": MAX_TOKENS,
    }
    t0 = time.time()
    resp = http_json(PEARL + "/v1/chat/completions", body, timeout=REQUEST_TIMEOUT)
    elapsed = time.time() - t0
    ok = "_error" not in resp and "choices" in resp
    return {
        "agent": agent["name"], "kind": agent["kind"], "round": round_no,
        "prompt": prompt, "ok": ok, "latency_s": round(elapsed, 2),
        "error": resp.get("_error") if not ok else None,
    }


def run_round(round_no, key):
    jobs = []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        futures = [
            pool.submit(send, a, p, round_no)
            for a in AGENTS for p in a[key]
        ]
        for f in as_completed(futures):
            r = f.result()
            jobs.append(r)
            log("    [round %d] %-16s %5.2fs %s"
                % (round_no, r["agent"], r["latency_s"],
                   "ok" if r["ok"] else "FAIL: %s" % r["error"]))
    return jobs


# ── Correlation ───────────────────────────────────────────────────────────

def aug_counters():
    """Augmentation outcomes as counters from pearl's /stats.

    These used to be scraped from `docker logs pearl-erl`, because the
    outcome existed only as an info-level log line. That worked from a
    shell on the host and nowhere else — notably not from inside the
    dashboard container, which has no docker socket. Reading counters
    instead makes the measurement work from anywhere and removes a
    dependency on log formatting staying stable.
    """
    s = http_json(PEARL + "/stats")
    if "_error" in s:
        return {}
    return {k: v for k, v in s.items()
            if k.startswith("memory_augmented_") or k.startswith("memory_empty_")}


def aug_delta(before, after):
    augmented, empty, byts = {}, {}, 0
    for k in set(before) | set(after):
        d = after.get(k, 0) - before.get(k, 0)
        if d <= 0:
            continue
        # Checked first: this key also starts with the augmented prefix.
        if k == "memory_augmented_bytes_total":
            byts = d
        elif k.startswith("memory_augmented_"):
            augmented[k[len("memory_augmented_"):]] = d
        elif k.startswith("memory_empty_"):
            empty[k[len("memory_empty_"):]] = d
    return {"augmented": sum(augmented.values()), "empty": sum(empty.values()),
            "bytes": byts, "by_backend": augmented, "empty_by_backend": empty}


def routing_decisions(limit=200):
    d = http_json(PEARL + "/routing/recent?limit=%d" % limit)
    return d.get("decisions", []) if "_error" not in d else []


# ── Unrouted backends ─────────────────────────────────────────────────────
# letta, lightrag, graphiti and trajrag are all running for real, but no
# semantic route currently points at them and trajrag is written only by
# vllm_proxy's compactor — so agent traffic alone leaves them at zero and
# proves nothing about them. This phase drives each through its real
# read/write path so the suite covers every component, and keeps the
# results reported separately so they are never confused with what the
# agents actually exercised.

UNROUTED_PROJECT = "sim_unrouted_probe"


def exercise_unrouted():
    results = {}

    # letta — episodic turns, through hybrid_memory_proxy's letta routes.
    http_json(HMP + "/memory/letta/add", {
        "user_id": UNROUTED_PROJECT,
        "content": [
            {"role": "user", "content": "We agreed to drop the Redis cache from billing"},
            {"role": "assistant", "content": "Understood, billing reads Postgres directly now"},
        ]}, timeout=60)
    r = http_json(HMP + "/memory/letta/search", {
        "user_id": UNROUTED_PROJECT, "query": "what happened to the cache"}, timeout=60)
    results["letta"] = {"wrote": 2, "recalled_chars": len(r.get("context", "") or ""),
                        "ok": bool(r.get("context"))}

    # lightrag — ingest a document, then retrieve a passage from it.
    http_json(LIGHTRAG + "/api/documents/add", {
        "doc_id": "sim-runbook", "title": "Simulation Runbook",
        "text": "The billing service listens on port 8090.\n\n"
                "The nightly reconciliation job must finish within 90 minutes "
                "or the payout batch is delayed.\n\n"
                "Rollback means redeploying the previous image tag."}, timeout=120)
    r = http_json(HMP + "/memory/lightrag/query",
                  {"query": "how long may reconciliation take"}, timeout=60)
    text = r.get("response", "") or r.get("context", "") or ""
    results["lightrag"] = {"wrote_docs": 1, "recalled_chars": len(text),
                           "ok": bool(text)}

    # graphiti — extract triples from prose, then traverse them.
    w = http_json(GRAPHITI + "/api/memory/add", {
        "user_id": UNROUTED_PROJECT,
        "messages": [{"role": "user", "content":
                      "The payout service depends on the bank API and is owned by "
                      "the payments team. Billing calls payout."}]}, timeout=180)
    r = http_json(HMP + "/memory/search", {
        "user_id": UNROUTED_PROJECT, "query": "payout", "backend": "graphiti"},
        timeout=60)
    results["graphiti"] = {"triples_written": w.get("triples", 0),
                           "extractor": w.get("extractor"),
                           "recalled_triples": r.get("count", 0),
                           "ok": bool(r.get("count"))}

    # trajrag — vllm_proxy's own memory: insert a trajectory, read it back
    # via the same contract vllm_trajrag.erl uses.
    http_json(TRAJRAG + "/insert", {
        "project_key": UNROUTED_PROJECT,
        "task_description": "Simulated compaction run",
        "steps": [
            {"step_number": 1, "action": "compact", "tool": "summarizer",
             "input": "session at 110k tokens", "output": "compacted to 40k",
             "success": True, "reasoning": "threshold reached"},
            {"step_number": 2, "action": "verify", "tool": "Bash",
             "input": "run smoke tests", "output": "1 failure", "success": False,
             "reasoning": "batch size too large"},
        ]}, timeout=60)
    r = http_json(TRAJRAG + "/query", {
        "project_key": UNROUTED_PROJECT, "max_steps": 20,
        "include_outputs": True}, timeout=60)
    results["trajrag"] = {"steps_written": 2, "steps_recalled": r.get("steps", 0),
                          "recalled_chars": len(r.get("summary", "") or ""),
                          "ok": bool(r.get("success") and r.get("steps"))}

    # codebase — read-only; the index is built out-of-band, so this only
    # confirms search works over whatever is already indexed.
    r = http_json(HMP + "/memory/search", {
        "user_id": UNROUTED_PROJECT,
        "query": "circuit breaker consecutive failures", "backend": "codebase"},
        timeout=60)
    results["codebase"] = {"results": r.get("count", 0), "ok": bool(r.get("count"))}

    return results


# ── Cleanup ───────────────────────────────────────────────────────────────
# A run writes into the real stores. Afterwards (unless --keep-data) all of
# it is deleted again: the agents' own projects, whose keys are computed
# the way pearl derives them from the "cwd:" line, and the probe data of
# exercise_unrouted(). The agent projects are also on hybrid_memory_proxy's
# task_memory_isolated_projects, so even during a run their records never
# reach a real project's context.

def project_key(cwd):
    """pearl_project_key:hash_key/1 over "cwd:<path>"."""
    return "proj_" + hashlib.sha256(("cwd:" + cwd).encode()).hexdigest()[:16].upper()


def cleanup():
    # mem0 extracts facts on a background worker. Wait until it is idle, or
    # facts from this run's last writes would land after the delete.
    for _ in range(120):
        ex = http_json(MEM0 + "/api/memory/stats").get("extraction") or {}
        if not ex.get("pending") and not ex.get("in_progress"):
            break
        time.sleep(1)
    out = {}
    for agent in AGENTS:
        key = project_key(agent["cwd"])
        out[agent["name"]] = {
            "project_key": key,
            "task_memory": http_json(HMP + "/memory/task_memory/delete",
                                     {"project_key": key}).get("deleted"),
            "mem0": http_json(MEM0 + "/api/memory/delete", {"user_id": key}).get("deleted"),
            "letta": http_json(LETTA + "/api/memory/delete", {"user_id": key}).get("deleted"),
        }
    out["probe"] = {
        "letta": http_json(LETTA + "/api/memory/delete",
                           {"user_id": UNROUTED_PROJECT}).get("deleted"),
        "graphiti": http_json(GRAPHITI + "/api/memory/delete",
                              {"user_id": UNROUTED_PROJECT}, timeout=60).get("deleted"),
        "trajrag": http_json(TRAJRAG + "/api/delete",
                             {"project_key": UNROUTED_PROJECT}).get("deleted"),
        "lightrag": http_json(LIGHTRAG + "/api/documents/delete",
                              {"doc_id": "sim-runbook"}).get("deleted"),
    }
    return out


# ── Report ────────────────────────────────────────────────────────────────

def delta(before, after):
    out = {}
    for k, v in after.items():
        if k == "pearl_stats":
            continue
        b = before.get(k, 0)
        if isinstance(v, int) and isinstance(b, int):
            out[k] = {"before": b, "after": v, "delta": v - b}
    return out


def build_report(started_at, health, before, after, rounds, decisions, aug_by_round):
    per_agent = defaultdict(lambda: {"requests": 0, "ok": 0, "failed": 0,
                                     "latencies": []})
    for r in rounds:
        a = per_agent[r["agent"]]
        a["requests"] += 1
        a["ok"] += 1 if r["ok"] else 0
        a["failed"] += 0 if r["ok"] else 1
        a["latencies"].append(r["latency_s"])

    agent_rows = {}
    for name, a in per_agent.items():
        lat = sorted(a["latencies"])
        agent_rows[name] = {
            "requests": a["requests"], "ok": a["ok"], "failed": a["failed"],
            "latency_avg_s": round(sum(lat) / len(lat), 2) if lat else 0,
            "latency_max_s": max(lat) if lat else 0,
        }

    # Only decisions from this run: the ring buffer may hold older ones.
    run_decisions = [d for d in decisions if d.get("ts", 0) >= started_at - 5]
    routes = Counter(d.get("route") for d in run_decisions)
    backends = Counter(d.get("memory_backend") for d in run_decisions)
    projects = {d.get("project_key") for d in run_decisions}
    scores = [d["score"] for d in run_decisions
              if isinstance(d.get("score"), (int, float))]

    per_project_route = defaultdict(Counter)
    for d in run_decisions:
        per_project_route[d.get("project_key")][d.get("route")] += 1

    aug_summary = {}
    for rnd, d in aug_by_round.items():
        total = d["augmented"] + d["empty"]
        aug_summary["round_%d" % rnd] = {
            "augmented": d["augmented"],
            "empty": d["empty"],
            "total_lookups": total,
            "augmentation_rate": round(d["augmented"] / total, 3) if total else 0.0,
            "bytes_total": d["bytes"],
            "by_backend": d["by_backend"],
        }

    return {
        "started_at": started_at,
        "generated_at": int(time.time()),
        "health": health,
        "baseline": {"task_memory_records": before.get("task_memory_records", 0),
                     "mem0_facts": before.get("mem0_facts", 0)},
        "agents": agent_rows,
        "requests": {
            "total": len(rounds),
            "ok": sum(1 for r in rounds if r["ok"]),
            "failed": sum(1 for r in rounds if not r["ok"]),
        },
        "routing": {
            "decisions_this_run": len(run_decisions),
            "by_route": dict(routes),
            "by_memory_backend": dict(backends),
            "distinct_project_keys": len(projects),
            "score_avg": round(sum(scores) / len(scores), 3) if scores else 0,
            "score_min": round(min(scores), 3) if scores else 0,
            "per_project_routes": {k: dict(v) for k, v in per_project_route.items()},
        },
        "augmentation": aug_summary,
        "components": delta(before, after),
        "pearl_stats_after": after.get("pearl_stats", {}),
        "unrouted_backends": {},
    }


def render(rep):
    L = []
    add = L.append
    add("=" * 74)
    add("AGENT SIMULATION — 1 Hermes + 5 Claude Code agents")
    add("=" * 74)

    add("\nSERVICE HEALTH")
    for k, v in rep["health"].items():
        add("  %-22s %s" % (k, v))

    r = rep["requests"]
    add("\nREQUESTS   total=%d  ok=%d  failed=%d" % (r["total"], r["ok"], r["failed"]))
    add("\nPER-AGENT")
    add("  %-16s %8s %5s %7s %9s %9s" % ("agent", "requests", "ok", "failed",
                                         "avg_s", "max_s"))
    for name, a in sorted(rep["agents"].items()):
        add("  %-16s %8d %5d %7d %9.2f %9.2f"
            % (name, a["requests"], a["ok"], a["failed"],
               a["latency_avg_s"], a["latency_max_s"]))

    rt = rep["routing"]
    add("\nSEMANTIC ROUTER")
    add("  decisions this run : %d" % rt["decisions_this_run"])
    add("  distinct projects  : %d   (must equal the agent count; 1 means"
        % rt["distinct_project_keys"])
    add("                        project_key derivation has collapsed)")
    add("  score avg / min    : %.3f / %.3f" % (rt["score_avg"], rt["score_min"]))
    add("  by route           : %s" % (rt["by_route"] or "-"))
    add("  by memory backend  : %s" % (rt["by_memory_backend"] or "-"))
    add("\n  per project:")
    for proj, routes in sorted(rt["per_project_routes"].items()):
        add("    %-24s %s" % (proj, dict(routes)))

    add("\nMEMORY AUGMENTATION  (round 2 should exceed round 1 — that is the")
    add("                      whole point: round 2 asks what round 1 taught)")
    base = rep.get("baseline", {})
    warm = base.get("task_memory_records", 0) + base.get("mem0_facts", 0)
    if warm:
        add("  NOTE: the store was NOT empty at start (%d task_memory + %d mem0"
            % (base.get("task_memory_records", 0), base.get("mem0_facts", 0)))
        add("        records already present), so round 1 was not a cold read and")
        add("        its rate is inflated. The round-1 vs round-2 delta is only")
        add("        meaningful against an empty store — clear the backends first")
        add("        if that is the number you care about.")
    for rnd in sorted(rep["augmentation"]):
        a = rep["augmentation"][rnd]
        add("  %-8s augmented=%-3d empty=%-3d rate=%.0f%%  bytes=%-7d %s"
            % (rnd, a["augmented"], a["empty"], a["augmentation_rate"] * 100,
               a["bytes_total"], a["by_backend"] or ""))

    add("\nCOMPONENT DELTAS")
    add("  %-24s %8s %8s %8s" % ("component", "before", "after", "delta"))
    for k, v in sorted(rep["components"].items()):
        mark = "" if v["delta"] == 0 else "  <-"
        add("  %-24s %8d %8d %8d%s" % (k, v["before"], v["after"], v["delta"], mark))

    un = rep.get("unrouted_backends") or {}
    if un:
        add("\nBACKENDS NO ROUTE TARGETS  (exercised directly — agent traffic")
        add("                            alone leaves these at zero, which")
        add("                            would prove nothing about them)")
        for name, v in sorted(un.items()):
            status = "ok" if v.get("ok") else "NO RECALL"
            detail = " ".join("%s=%s" % (k, val) for k, val in sorted(v.items())
                              if k != "ok")
            add("  %-12s %-10s %s" % (name, status, detail))

    add("\nPEARL COUNTERS (cumulative)")
    for k, v in sorted(rep["pearl_stats_after"].items()):
        add("  %-32s %s" % (k, v))
    add("=" * 74)
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="tests/agent_simulation_report.json")
    ap.add_argument("--text-out", default="tests/agent_simulation_report.txt")
    ap.add_argument("--keep-data", action="store_true",
                    help="leave this run's test data in the memory stores "
                         "(by default it is deleted at the end)")
    args = ap.parse_args()

    started_at = int(time.time())
    log("Checking service health...")
    health = health_report()
    down = [k for k, v in health.items() if v in ("down", "unknown")]
    if down:
        log("  WARNING: not healthy: %s" % ", ".join(down))
        log("  Continuing anyway — the report records what each component did.")
    for k, v in health.items():
        log("  %-22s %s" % (k, v))

    before = snapshot()
    log("\nBaseline: task_memory=%d mem0=%d letta=%d graphiti_rel=%d trajrag=%d"
        % (before["task_memory_records"], before["mem0_facts"],
           before["letta_turns"], before["graphiti_relationships"],
           before["trajrag_steps"]))

    all_rounds = []
    aug_by_round = {}

    log("\nROUND 1 — cold: agents state facts and do work")
    c0 = aug_counters()
    all_rounds += run_round(1, "round1")
    # Writes are fire-and-forget; give them a moment to land before reading.
    time.sleep(4)
    c1 = aug_counters()
    aug_by_round[1] = aug_delta(c0, c1)

    log("\nROUND 2 — warm: agents ask what round 1 established")
    all_rounds += run_round(2, "round2")
    time.sleep(4)
    aug_by_round[2] = aug_delta(c1, aug_counters())

    log("\nPHASE 3 — backends no route targets, exercised directly")
    unrouted = exercise_unrouted()
    for name, v in sorted(unrouted.items()):
        log("    %-12s %s" % (name, "ok" if v.get("ok") else "NO RECALL"))

    after = snapshot()
    decisions = routing_decisions()
    rep = build_report(started_at, health, before, after, all_rounds,
                       decisions, aug_by_round)
    rep["unrouted_backends"] = unrouted

    if args.keep_data:
        log("\nCLEANUP skipped (--keep-data): this run's test data stays in the stores")
    else:
        log("\nCLEANUP — deleting everything this run wrote")
        rep["cleanup"] = cleanup()
        for name, v in rep["cleanup"].items():
            log("    %-16s %s" % (name, {k: x for k, x in v.items() if k != "project_key"}))

    text = render(rep)
    log("\n" + text)

    with open(args.out, "w") as fh:
        json.dump(rep, fh, indent=2)
    with open(args.text_out, "w") as fh:
        fh.write(text + "\n")
    log("\nWrote %s and %s" % (args.out, args.text_out))

    return 0 if rep["requests"]["failed"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
