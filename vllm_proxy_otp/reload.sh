#!/usr/bin/env bash
# reload.sh — re-reads config/sys.config and applies proxy-side values
# LIVE, without restarting the node (live sessions, stats, and any
# running vLLM process are untouched).
#
# NOTE: vLLM-launch-time settings (vllm_model_path, vllm_bin, vllm_dtype,
# etc) only take effect on vLLM's NEXT start/restart — this does NOT
# restart vLLM itself. If you changed one of those, follow up with:
#   ./vllm-ctl.sh vllm-restart
#
# Equivalent to: curl -X POST http://localhost:<port>/admin/reload
set -euo pipefail
cd "$(dirname "$0")"

PORT="${VLLM_PROXY_PORT:-8002}"

echo "Reloading config from config/sys.config via http://localhost:${PORT}/admin/reload ..."
RESPONSE=$(curl -sf -X POST "http://localhost:${PORT}/admin/reload")
echo "$RESPONSE" | python3 -m json.tool 2>/dev/null || echo "$RESPONSE"
