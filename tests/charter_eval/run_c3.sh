#!/usr/bin/env bash
# Measure each guard candidate (docs/CHARTER-PLAN.md, C3): one at a time in a
# temporary vLLM container on 127.0.0.1:18990, against tests/charter_eval's
# sets; then the main coder model with the same charter prompt, as a
# baseline. Nothing live changes: the coder is only queried.
#
#   tests/charter_eval/run_c3.sh            # candidates in /home/fvllmp/models/guard
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
MODELS=${GUARD_MODELS_DIR:-/home/fvllmp/models/guard}
IMAGE=${VLLM_IMAGE:-vllm/vllm-openai:v0.26.0}
OUT=${OUT:-$HERE/results.jsonl}
[[ -n "${ONLY:-}" ]] || : > "$OUT"

gpu_mib() {   # GPU memory of the guard-test container's processes
    local total=0 pid cid
    while IFS=, read -r pid mem; do
        cid=$(grep -oE '[0-9a-f]{64}' /proc/$pid/cgroup 2>/dev/null | head -1)
        [[ -n "$cid" && "$(docker inspect -f '{{.Name}}' ${cid:0:12} 2>/dev/null)" == /guard-test ]] && total=$((total + ${mem% MiB}))
    done < <(nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader 2>/dev/null)
    echo $total
}

candidate() {   # candidate <dir> <adapter> [extra vllm args...]
    local dir=$1 adapter=$2; shift 2
    [[ -z "${ONLY:-}" || " $ONLY " == *" $dir "* ]] || return 0
    docker rm -f guard-test >/dev/null 2>&1
    docker run -d --name guard-test --gpus all -p 127.0.0.1:18990:8000 \
        -v "$MODELS:/models:ro" -e HF_HUB_OFFLINE=1 "$IMAGE" \
        --model "/models/$dir" --served-model-name guard --max-model-len 8192 \
        --gpu-memory-utilization 0.08 --kv-cache-memory 2147483648 "$@" >/dev/null
    for _ in $(seq 1 90); do
        curl -sf -m 3 http://127.0.0.1:18990/health >/dev/null && break
        docker ps --format '{{.Names}}' | grep -qx guard-test || break
        sleep 5
    done
    if ! curl -sf -m 3 http://127.0.0.1:18990/health >/dev/null; then
        echo "{\"label\": \"$dir\", \"error\": \"did not start\"}" | tee -a "$OUT"
        docker logs --tail 5 guard-test 2>&1 | cut -c1-200
        docker rm -f guard-test >/dev/null 2>&1; return
    fi
    local mem; mem=$(gpu_mib)
    python3 "$HERE/eval_guard.py" "$adapter" http://127.0.0.1:18990 "$dir" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); d['gpu_mib']=$mem; print(json.dumps(d))" | tee -a "$OUT"
    docker rm -f guard-test >/dev/null 2>&1
}

candidate Qwen3Guard-Gen-0.6B qwen3guard
candidate Qwen3Guard-Gen-4B qwen3guard --quantization fp8
candidate granite-guardian-3.2-5b granite --quantization fp8
candidate Qwen3-4B-Instruct-2507 policy --quantization fp8
# Baseline: the main coder with the charter prompt (no extra memory).
[[ -z "${ONLY:-}" || " $ONLY " == *" coder-baseline "* ]] && docker run --rm --network dgx-spark_stack-net -v "$HERE/../..:/repo:ro" -e GUARD_MODEL=Qwen3-Coder-Next \
    --entrypoint python3 mem0-backend:latest /repo/tests/charter_eval/eval_guard.py policy http://vllm-server:8001 coder-baseline \
    | tee -a "$OUT"
