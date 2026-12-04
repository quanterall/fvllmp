#!/usr/bin/env bash
# start.sh — builds (if needed) and runs vllm_proxy_otp in the FOREGROUND.
#
# Intended as the systemd unit's ExecStart (systemd itself handles
# daemonizing/supervision — see vllm-proxy-otp.service). Also fine to run
# manually for testing: Ctrl-C stops it cleanly, which (via vllm_proc's
# terminate/2) also takes vLLM down with it if vllm_managed=true.
#
# For day-to-day operation once installed as a systemd service, use
# vllm-ctl.sh instead — it wraps systemctl + the HTTP control endpoints
# into one consistent interface.
set -euo pipefail
cd "$(dirname "$0")"

# Exported so vllm_config:reload/0 (and reload.sh) can find this exact
# file regardless of the process's working directory at runtime —
# without this, `reload` would silently fall back to a relative
# "config/sys.config" path that may not resolve correctly under systemd.
export VLLM_PROXY_CONFIG_FILE="$(pwd)/config/sys.config"

mkdir -p log

echo "Building release..."
rebar3 release

echo "Config file: $VLLM_PROXY_CONFIG_FILE"
echo "Starting vllm_proxy_otp in foreground (PID $$)..."
exec _build/default/rel/vllm_proxy/bin/vllm_proxy foreground
