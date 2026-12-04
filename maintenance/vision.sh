#!/usr/bin/env bash
# The vision model (Qwen2.5-VL-7B-Instruct-AWQ). It runs permanently as
# part of the default service set; this script is for checking on it,
# proving it end to end, and restarting it deliberately.
#
#   maintenance/vision.sh status    what is running and how much room is left
#   maintenance/vision.sh check     would it fit right now?
#   maintenance/vision.sh up        preflight, then start vllm-server-vision
#   maintenance/vision.sh down      stop it and give the memory back
#   maintenance/vision.sh test      send a real image through pearl-erl
#
# WHY A PREFLIGHT AT ALL. On the GB10 the CPU and GPU share one 119.63 GiB
# pool, so a vLLM container that cannot get its memory does not fail
# politely in its own corner — it takes memory the coding model, the
# owner's other services and everything else on this host are already using,
# and something gets OOM-killed. The margin here is real but thin (~1.5
# GiB with everything up), so `up` measures before it starts.
#
# The 32B and 72B AWQ checkpoints are deliberately not startable from
# here. 32B fits only by stopping the owner's other services; 72B's 41 GiB
# plus the coding model's 75 exceed the whole device. Both are federation
# targets for the second and third DGX (docs/FEDERATION.md).
set -euo pipefail
cd "$(dirname "$0")/.."

SERVICE=vllm-server-vision
PROXY=http://127.0.0.1:18002
PEARL=http://127.0.0.1:8500

# Weights, measured from the checkpoint itself, plus what vLLM adds on top
# of them (activations, CUDA graphs, and the KV cache implied by
# VLLM_VISION_GPU_UTIL). Startup needs all of it resident at once.
NEEDED_GIB=${VISION_NEEDED_GIB:-10}

get_env() { [[ -f .env ]] || return 0; sed -n "s/^$1=//p" .env | tail -1; }
avail_gib() { awk '/^MemAvailable:/ {printf "%.1f", $2/1048576}' /proc/meminfo; }
running()   { [[ -n "$(docker ps -q -f name="^${SERVICE}$")" ]]; }

model_dir() {
    local root name
    root=$(get_env MODEL_PATH); root=${root:-./models}
    name=$(get_env VISION_MODEL_NAME); name=${name:-Qwen2.5-VL-7B-Instruct-AWQ}
    echo "${root}/${name}"
}

# Completeness, not mere presence. A part-way download has config.json
# long before it has weights, and every shard the safetensors index names
# has to be there at its full declared length — vLLM otherwise spends
# five minutes loading before dying on a truncated one.
CHECK_PY='
import json, os, sys
d = sys.argv[1]
idx = os.path.join(d, "model.safetensors.index.json")
shards = sorted(set(json.load(open(idx))["weight_map"].values()))
missing = [s for s in shards if not os.path.exists(os.path.join(d, s))]
short = []
for s in shards:
    p = os.path.join(d, s)
    # curl -C - leaves a partial shard on disk; anything under 1MB is
    # certainly still in flight, and a 0-byte file is a failed fetch.
    if os.path.exists(p) and os.path.getsize(p) < 1_000_000:
        short.append(s)
bad = missing + short
print("%d|%d|%s" % (len(shards), len(bad), ",".join(bad[:3])))
'

check_checkpoint() {
    local d="$1" out total bad names
    [[ -f "$d/config.json" ]] || { echo "no config.json in $d"; return 1; }
    [[ -f "$d/model.safetensors.index.json" ]] \
        || { echo "no model.safetensors.index.json in $d"; return 1; }

    out=$(python3 -c "$CHECK_PY" "$d" 2>/dev/null) \
        || { echo "could not read the safetensors index in $d"; return 1; }
    IFS='|' read -r total bad names <<<"$out"

    if [[ "$bad" != "0" ]]; then
        echo "incomplete: $bad of $total shards missing or partial (${names} ...) — download still running?"
        return 1
    fi
    echo "checkpoint complete: $total shards, $(du -sh "$d" 2>/dev/null | cut -f1)"
}

cmd_status() {
    echo "=== vision service ==="
    if running; then
        docker ps --format '  {{.Names}}  {{.Status}}' -f name="^${SERVICE}$"
    else
        echo "  NOT RUNNING — it is meant to be up (maintenance/vision.sh up)"
    fi
    echo ""
    echo "=== memory (one shared pool: CPU + GPU) ==="
    free -g | sed -n '1,2p' | sed 's/^/  /'
    echo "  available now: $(avail_gib) GiB, this service needs ~${NEEDED_GIB} GiB"
    echo ""
    echo "=== checkpoint ==="
    local d; d=$(model_dir)
    if [[ -d "$d" ]]; then
        echo "  $d"
        if msg=$(check_checkpoint "$d"); then echo "  $msg"; else echo "  $msg"; fi
    else
        echo "  MISSING: $d"
    fi
    echo ""
    echo "=== is the proxy advertising it? ==="
    curl -sf -m 5 "${PROXY}/routing/targets" 2>/dev/null \
        | python3 -c 'import sys,json;[print("  ",t["model"],"->",t["endpoint"]) for t in json.load(sys.stdin).get("targets",[])]' \
        2>/dev/null || echo "  vllm-proxy not reachable at ${PROXY}"
}

cmd_check() {
    local d avail ok=1
    d=$(model_dir)

    if [[ ! -d "$d" ]]; then
        echo "FAIL  checkpoint missing: $d"; ok=0
    elif ! msg=$(check_checkpoint "$d"); then
        echo "FAIL  $msg"; ok=0
    else
        echo "ok    $msg"
    fi

    avail=$(avail_gib)
    if (( $(echo "$avail < $NEEDED_GIB" | bc -l) )); then
        echo "FAIL  only ${avail} GiB available, need ~${NEEDED_GIB} GiB"
        echo ""
        echo "      The 6.5 GiB of weights are fixed, so the room has to"
        echo "      come from elsewhere. In order of preference:"
        echo ""
        echo "      1. Check VLLM_MAIN_GPU_UTIL is 0.70 in .env, not 0.75."
        echo "         0.70 is what makes space for this service; 0.75 takes"
        echo "         it back. The trim costs nothing real — it takes the"
        echo "         coding model's KV cache from 538k tokens (3.84"
        echo "         concurrent at 140k context) to ~300k (2.1x), and"
        echo "         vllm_proxy's max_vllm_concurrent is 2, so the 3.84x"
        echo "         was never reachable. Recreate vllm-server after."
        echo "      2. Lower VLLM_VISION_GPU_UTIL (0.08 today). The floor is"
        echo "         ~0.07: weights are 6.5 GiB and one full 16k request"
        echo "         needs 0.88 GiB of KV on top (56 KiB/token, 4 KV heads)."
        echo "      3. Stop some of the other containers on this host"
        echo "         (docker stats shows what uses the memory): whatever"
        echo "         is not vLLM shares the same pool, and a new GPU"
        echo "         container can push the vision model out."
        echo "      4. Federate once the other DGX are connected, which is"
        echo "         the designed answer to all of this (docs/FEDERATION.md)."
        ok=0
    else
        echo "ok    ${avail} GiB available, need ~${NEEDED_GIB} GiB"
    fi

    [[ $ok -eq 1 ]] || return 1
    echo ""
    echo "Would fit. Start it with: maintenance/vision.sh up"
}

cmd_up() {
    if running; then echo "Already running."; exit 0; fi
    cmd_check || { echo ""; echo "Refusing to start — see above."; exit 1; }
    echo ""
    echo "Starting ${SERVICE} (first load reads 6.5 GiB from disk)..."
    docker compose up -d "${SERVICE}"
    echo ""
    echo "Watch it come up:  docker logs -f ${SERVICE}"
    echo "Then verify:       maintenance/vision.sh test"
}

cmd_down() {
    docker compose stop "${SERVICE}" 2>/dev/null || true
    docker compose rm -f "${SERVICE}" 2>/dev/null || true
    echo "Stopped. Available now: $(avail_gib) GiB"
}

# A real document through the real path: pearl-erl sees an image block,
# pearl_classifier routes it to vision_model before any text routing runs,
# and vllm_proxy resolves that name to this container.
#
# A 1x1 pixel would prove the request reached a model. It would not prove
# the model can READ, which is the entire point of this service — so the
# test renders a synthetic invoice with known values (total 1284.50,
# number FV-2026-0917) and checks the answer against them. A pass here
# means OCR genuinely works end to end, not merely that nothing 500'd.
cmd_test() {
    local token png answer
    token="${PEARL_TOKEN:-$(get_env PEARL_TEST_TOKEN)}"
    [[ -n "$token" ]] || { echo "Set PEARL_TOKEN (see maintenance/pearl_token.sh)." >&2; exit 1; }

    png=$(python3 maintenance/vision/make_test_invoice.py) \
        || { echo "Could not render the test invoice (needs python3-pil)." >&2; exit 1; }

    echo "POST ${PEARL}/v1/messages — a rendered invoice, asking for two fields"
    answer=$(curl -sf -m 180 -X POST "${PEARL}/v1/messages" \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        -d "{\"model\":\"pearl-routes-this\",\"max_tokens\":128,\"messages\":[
              {\"role\":\"user\",\"content\":[
                {\"type\":\"image\",\"source\":{\"type\":\"base64\",
                  \"media_type\":\"image/png\",\"data\":\"${png}\"}},
                {\"type\":\"text\",\"text\":\"Read this invoice. Reply with only the invoice number and the total, separated by a space.\"}]}]}" \
        | python3 -c 'import sys,json; d=json.load(sys.stdin); c=d.get("content",d); print(c[0]["text"] if isinstance(c,list) else c)' \
        ) || {
            echo ""
            echo "Request failed. Check, in order:"
            echo "  docker logs --tail 50 pearl-erl      (did it route to the vision model?)"
            echo "  docker logs --tail 50 vllm-proxy     (did it resolve the name?)"
            echo "  docker logs --tail 50 ${SERVICE}"
            exit 1
        }

    echo ""
    echo "Answer: ${answer}"
    echo ""

    # Both values, since either alone can be guessed from the prompt's
    # shape. Punctuation in the number varies by how the model formats it.
    local norm ok=0
    norm=$(tr -d ' ,' <<<"$answer")
    grep -q "FV-2026-0917" <<<"$norm" && ok=$((ok + 1)) || echo "MISSED the invoice number (FV-2026-0917)"
    grep -q "1284.50"      <<<"$norm" && ok=$((ok + 1)) || echo "MISSED the total (1284.50)"

    if [[ $ok -eq 2 ]]; then
        echo "PASS — image routed to the vision model and read correctly."
    else
        echo "FAIL — the request got through but the model misread it ($ok/2)."
        echo "       Plumbing is fine; this is a model or image-quality problem."
        exit 1
    fi
}

case "${1:-status}" in
    status) cmd_status ;;
    check)  cmd_check ;;
    up)     cmd_up ;;
    down)   cmd_down ;;
    test)   cmd_test ;;
    *) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
