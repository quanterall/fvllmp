#!/usr/bin/env bash
# Calibrate the federation's credit weights (vllm_federation_ledger) from a
# vLLM's own counters: how much longer generating a token takes than reading
# one, per model, on this hardware.
#
#   maintenance/credit_calibrate.sh [vllm-metrics-url ...]
#       default: this DGX's coder (http://127.0.0.1:18001/metrics)
#
# Per model it prints seconds per prompt token (prefill time / prompt
# tokens) and per generated token (decode time / generated tokens), and
# their ratio: the "generated" weight, when "prompt" is 1. The counters are
# since that vLLM started, so run it after real use, on the reference DGX.
#
# An upper bound: the times are per request, and requests partly overlap on
# the GPU (batching), which inflates decode more than prefill. The point is
# one table every member uses, not a perfect price; federation_credit_weights
# in sys.config holds it (docs/FEDERATION.md, "Sharing between owners").
set -euo pipefail
URLS=("$@")
[[ ${#URLS[@]} -gt 0 ]] || URLS=(http://127.0.0.1:18001/metrics)
for url in "${URLS[@]}"; do
    curl -sf -m 10 "$url" | python3 -c '
import re, sys
want = {"vllm:prompt_tokens_total": "pt", "vllm:generation_tokens_total": "gt",
        "vllm:request_prefill_time_seconds_sum": "ps", "vllm:request_decode_time_seconds_sum": "ds"}
by = {}
for line in sys.stdin:
    m = re.match(r"^(vllm:[a-z_]+)\{([^}]*)\} ([0-9.e+]+)$", line.strip())
    if not m or m.group(1) not in want: continue
    model = re.search(r"model_name=\"([^\"]+)\"", m.group(2))
    by.setdefault(model.group(1) if model else "?", {})[want[m.group(1)]] = float(m.group(3))
for model, v in sorted(by.items()):
    if v.get("pt") and v.get("gt") and "ps" in v and "ds" in v:
        pt, gt = v["pt"], v["gt"]
        sp, sg = v["ps"] / pt, v["ds"] / gt
        print(f"{model}: {sp*1000:.3f} ms/prompt token, {sg*1000:.2f} ms/generated token, "
              f"generated weight {sg/sp:.0f} (prompt 1); from {pt:.0f} prompt and {gt:.0f} generated tokens")
    else:
        print(f"{model}: not enough data yet")
' || echo "$url: no answer"
done
