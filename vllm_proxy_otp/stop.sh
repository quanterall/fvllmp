#!/usr/bin/env bash
# stop.sh — gracefully stops vllm_proxy_otp.
#
# Uses the release's built-in `stop` command, which connects to the
# running node over Erlang distribution and tells it to shut down
# normally. This runs the full OTP supervisor shutdown sequence —
# crucially including vllm_proc's terminate/2, which sends vLLM a clean
# SIGTERM (with a grace period, escalating to SIGKILL if needed) BEFORE
# the node itself exits. So this one command takes down vLLM too when
# vllm_managed=true — no separate step needed, and no orphaned GPU
# process left behind.
#
# If running under systemd, prefer `systemctl stop vllm-proxy-otp` (or
# `./vllm-ctl.sh stop`) instead — systemd will call this same release
# stop command via ExecStop, but also handles supervision/restart-policy
# bookkeeping correctly.
set -euo pipefail
cd "$(dirname "$0")"

export VLLM_PROXY_CONFIG_FILE="$(pwd)/config/sys.config"

REL_BIN="_build/default/rel/vllm_proxy/bin/vllm_proxy"

if [ ! -x "$REL_BIN" ]; then
    echo "Release not found at $REL_BIN — nothing to stop (or run start.sh first)."
    exit 0
fi

echo "Stopping vllm_proxy_otp gracefully (this also stops vLLM if proxy-managed)..."
"$REL_BIN" stop
echo "Stopped."
