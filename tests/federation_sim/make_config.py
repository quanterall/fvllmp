"""Builds the two test configs for tests/federation_sim from the real
vllm_proxy_otp/config/sys.config: each proxy talks to its own fake vLLM,
TrajRAG is off, federation is on and polls every second.

    python3 make_config.py <sys.config> <out dir>
        -> sys-a.config, sys-b.config, peers-a/local.config, peers-b/local.config
"""
import os
import sys

src, out = sys.argv[1], sys.argv[2]
base = open(src, encoding="utf-8").read()

# What differs per DGX goes where it does in production: local.config
# next to peers.config (vllm_config:apply_local). The vision model lives on
# B only (model_registry #{peer => ...} on A), A also names a model placed
# on a DGX that does not exist, and B lends its vision slot too.
LOCAL = {
    "a": '{model_registry, #{<<"Qwen2.5-VL-7B-Instruct">> => #{peer => <<"dgx-b">>},\n'
         '                   <<"ghost-model">> => #{peer => <<"dgx-c">>}}}.\n',
    "b": '{model_registry, #{<<"Qwen2.5-VL-7B-Instruct">> => #{endpoint => <<"http://stub-b:8001">>}}}.\n'
         '{federation_share, #{<<"Qwen2.5-VL-7B-Instruct">> => 1}}.\n',
}

for side in "ab":
    s = base
    for old, new in [
        ('{vllm_host,            "vllm-server"}', '{vllm_host,            "stub-%s"}' % side),
        ("http://vllm-server:8001", "http://stub-%s:8001" % side),
        ("{trajrag_enabled,         true}", "{trajrag_enabled,         false}"),
        ("{federation_enabled,            false}", "{federation_enabled,            true}"),
        ("{federation_poll_interval_ms,   5000}", "{federation_poll_interval_ms,   1000}"),
    ]:
        if old not in s:
            sys.exit("make_config: %r not found in %s; update this script" % (old, src))
        s = s.replace(old, new)
    path = os.path.join(out, "sys-%s.config" % side)
    with open(path, "w", encoding="utf-8") as f:
        f.write(s)
    os.chmod(path, 0o644)
    local_dir = os.path.join(out, "peers-%s" % side)
    os.makedirs(local_dir, exist_ok=True)
    with open(os.path.join(local_dir, "local.config"), "w", encoding="utf-8") as f:
        f.write(LOCAL[side])
