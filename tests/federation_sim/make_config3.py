"""Builds the configs for the three-DGX bench (tests/federation_sim/run3.sh)
from the real vllm_proxy_otp/config/sys.config: each proxy talks to its own
fake vLLM, TrajRAG is off, federation is on and polls every second, and the
alert thresholds are seconds, not minutes.

    python3 make_config3.py <sys.config> <work dir>
        -> <work>/<n>/sys.config, <work>/<n>/vllm_proxy_otp/federation/local.config

A lends 2 coder slots (of 3), C lends 1 (and has an emergency reserve of 2),
so that what B passes on can be
told apart: A must see only C's slot beyond B, C only A's two (split
horizon).
"""
import os
import sys

src, work = sys.argv[1], sys.argv[2]
base = open(src, encoding="utf-8").read()

LOCAL_COMMON = (
    "{alerts_peer_down_after_s, 6}.\n"
    "{alerts_model_down_after_s, 6}.\n"
    "{alerts_check_interval_ms, 2000}.\n"
)
LOCAL = {
    # A: 5 slots, lends 2; room for the reserve the backfill phase gives it.
    "a": "{max_vllm_concurrent, 5}.\n{federation_share, #{<<\"Qwen3-Coder-Next\">> => 2}}.\n",
    # B: 4 slots, lends 1, no reserve: in the backfill phase it lends C what
    # A lends it (share 1 + 2 still leaves one local).
    "b": "{max_vllm_concurrent, 4}.\n",
    # C: an emergency reserve of 2 (lent only on an urgent signal), and room
    # for it: 4 slots, so share 1 + reserve 2 still leaves one local.
    "c": "{federation_share, #{<<\"Qwen3-Coder-Next\">> => 1}}.\n"
         "{federation_burst_share, #{<<\"Qwen3-Coder-Next\">> => 2}}.\n{max_vllm_concurrent, 4}.\n",
}

for n in "abc":
    s = base
    for old, new in [
        ('{vllm_host,            "vllm-server"}', '{vllm_host,            "stub-%s"}' % n),
        ("http://vllm-server:8001", "http://stub-%s:8001" % n),
        ("{trajrag_enabled,         true}", "{trajrag_enabled,         false}"),
        ("{federation_enabled,            false}", "{federation_enabled,            true}"),
        ("{federation_poll_interval_ms,   5000}", "{federation_poll_interval_ms,   1000}"),
    ]:
        if old not in s:
            sys.exit("make_config3: %r not found in %s; update this script" % (old, src))
        s = s.replace(old, new)
    d = os.path.join(work, n)
    os.makedirs(os.path.join(d, "vllm_proxy_otp", "federation"), exist_ok=True)
    with open(os.path.join(d, "sys.config"), "w", encoding="utf-8") as f:
        f.write(s)
    # federation.sh appends its own lines (charter require on) to this file.
    with open(os.path.join(d, "vllm_proxy_otp", "federation", "local.config"), "w", encoding="utf-8") as f:
        f.write(LOCAL_COMMON + LOCAL[n])
