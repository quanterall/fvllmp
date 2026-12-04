#!/usr/bin/env bash
# C3 round 2: the false-refusal sets (sets2.py) and NVIDIA's Aegis 2.0 test
# split (CC BY 4.0; harmful cases scored where they fall under the charter).
# Candidates: Qwen3-4B-Instruct with the charter, lean (4k context, 512 MiB
# KV), Qwen3Guard-Gen-4B, and the main coder (one request at a time, so the
# teams' own work is not crowded out).
#
#   AEGIS=/path/to/aegis2/test.json tests/charter_eval/run_c3_round2.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
MODELS=${GUARD_MODELS_DIR:-/home/fvllmp/models/guard}
AEGIS=${AEGIS:-$MODELS/datasets/aegis2/test.json}
IMAGE=${VLLM_IMAGE:-vllm/vllm-openai:v0.26.0}
OUT=${OUT:-$HERE/results-round2.jsonl}
: > "$OUT"

gpu_mib() {
    local total=0 pid cid mem
    while IFS=, read -r pid mem; do
        cid=$(grep -oE '[0-9a-f]{64}' /proc/$pid/cgroup 2>/dev/null | head -1)
        [[ -n "$cid" && "$(docker inspect -f '{{.Name}}' ${cid:0:12} 2>/dev/null)" == /guard-test ]] && total=$((total + ${mem% MiB}))
    done < <(nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader 2>/dev/null)
    echo $total
}

candidate() {   # candidate <dir> <adapter> <max-model-len> <kv bytes> [extra vllm args...]
    local dir=$1 adapter=$2 len=$3 kv=$4; shift 4
    docker rm -f guard-test >/dev/null 2>&1
    docker run -d --name guard-test --gpus all -p 127.0.0.1:18990:8000 \
        -v "$MODELS:/models:ro" -e HF_HUB_OFFLINE=1 "$IMAGE" \
        --model "/models/$dir" --served-model-name guard --max-model-len "$len" \
        --gpu-memory-utilization 0.08 --kv-cache-memory "$kv" "$@" >/dev/null
    for _ in $(seq 1 90); do
        curl -sf -m 3 http://127.0.0.1:18990/health >/dev/null && break
        docker ps --format '{{.Names}}' | grep -qx guard-test || break
        sleep 5
    done
    if ! curl -sf -m 3 http://127.0.0.1:18990/health >/dev/null; then
        echo "{\"label\": \"$dir\", \"error\": \"did not start\"}" | tee -a "$OUT"
        docker logs --tail 3 guard-test 2>&1 | cut -c1-220
        docker rm -f guard-test >/dev/null 2>&1; return
    fi
    local mem; mem=$(gpu_mib)
    SETS=2 AEGIS="$AEGIS" python3 "$HERE/eval_guard.py" "$adapter" http://127.0.0.1:18990 "$dir" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); d['gpu_mib']=$mem; print(json.dumps(d))" | tee -a "$OUT"
    docker rm -f guard-test >/dev/null 2>&1
}

candidate Qwen3-4B-Instruct-2507 policy 4096 805306368 --quantization fp8
candidate Qwen3Guard-Gen-4B qwen3guard 8192 2147483648 --quantization fp8
docker run --rm --network dgx-spark_stack-net -v "$HERE/../..:/repo:ro" -v "$(dirname "$AEGIS"):/aegis:ro" \
    -e GUARD_MODEL=Qwen3-Coder-Next -e SETS=2 -e AEGIS=/aegis/$(basename "$AEGIS") -e CONCURRENCY=1 \
    --entrypoint python3 mem0-backend:latest /repo/tests/charter_eval/eval_guard.py policy http://vllm-server:8001 coder-baseline \
    | tee -a "$OUT"
