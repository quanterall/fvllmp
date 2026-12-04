#!/usr/bin/env bash
# vllm-ctl.sh — single entry point for day-to-day operation of
# vllm_proxy_otp and the vLLM process it manages.
#
# Usage:
#   ./vllm-ctl.sh start            Start the proxy (systemctl if installed
#                                   as a service, else start.sh directly)
#   ./vllm-ctl.sh stop             Stop the proxy (and vLLM, if managed)
#   ./vllm-ctl.sh restart          Restart the proxy
#   ./vllm-ctl.sh reload           Hot-reload proxy config (no restart)
#   ./vllm-ctl.sh status           Combined proxy + vLLM + stats summary
#   ./vllm-ctl.sh vllm-start       Start vLLM (proxy must already be up)
#   ./vllm-ctl.sh vllm-stop        Stop vLLM only (proxy keeps running)
#   ./vllm-ctl.sh vllm-restart     Restart vLLM only
#   ./vllm-ctl.sh logs proxy [-f]  Tail the proxy's own log
#   ./vllm-ctl.sh logs vllm [-f]   Tail vLLM's captured stdout/stderr
#
# All vllm-* and status/reload subcommands talk to the proxy's own HTTP
# API (so they work identically whether the proxy is running under
# systemd, in a screen/tmux session, or via start.sh directly).
set -euo pipefail
cd "$(dirname "$0")"

PORT="${VLLM_PROXY_PORT:-8002}"
BASE="http://localhost:${PORT}"
SERVICE="vllm-proxy-otp"
LOG_DIR="log"

have_systemd_unit() {
    command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files "${SERVICE}.service" 2>/dev/null | grep -q "${SERVICE}.service"
}

proxy_reachable() {
    curl -sf -m 2 "${BASE}/health" >/dev/null 2>&1
}

pretty_json() {
    python3 -m json.tool 2>/dev/null || cat
}

cmd_start() {
    if have_systemd_unit; then
        echo "Starting via systemctl..."
        sudo systemctl start "${SERVICE}"
    else
        echo "No systemd unit found — running start.sh directly (foreground)."
        echo "For a backgrounded/supervised setup, see vllm-proxy-otp.service."
        exec ./start.sh
    fi
}

cmd_stop() {
    if have_systemd_unit; then
        echo "Stopping via systemctl..."
        sudo systemctl stop "${SERVICE}"
    else
        ./stop.sh
    fi
}

cmd_restart() {
    if have_systemd_unit; then
        echo "Restarting via systemctl..."
        sudo systemctl restart "${SERVICE}"
    else
        ./stop.sh || true
        echo "Run ./start.sh again (foreground) to bring it back up."
    fi
}

cmd_reload() {
    ./reload.sh
}

cmd_status() {
    if ! proxy_reachable; then
        echo "Proxy: NOT REACHABLE at ${BASE}"
        if have_systemd_unit; then
            echo ""
            echo "systemctl status:"
            systemctl status "${SERVICE}" --no-pager -l || true
        fi
        exit 1
    fi

    echo "=== Proxy health ==="
    curl -sf "${BASE}/health" | pretty_json
    echo ""
    echo "=== vLLM status ==="
    curl -sf "${BASE}/vllm/status" | pretty_json
    echo ""
    echo "=== Stats ==="
    curl -sf "${BASE}/stats" | pretty_json
    echo ""
    echo "=== Active sessions ==="
    curl -sf "${BASE}/sessions" | pretty_json
}

cmd_vllm_start() {
    require_proxy_reachable
    echo "Starting vLLM..."
    curl -sf -X POST "${BASE}/vllm/start" | pretty_json
}

cmd_vllm_stop() {
    require_proxy_reachable
    echo "Stopping vLLM (proxy stays up)..."
    curl -sf -X POST "${BASE}/vllm/stop" | pretty_json
}

cmd_vllm_restart() {
    require_proxy_reachable
    echo "Restarting vLLM..."
    curl -sf -X POST "${BASE}/vllm/restart" | pretty_json
}

cmd_logs() {
    local which="${1:-}"
    local follow="${2:-}"
    case "$which" in
        proxy)
            local f="${LOG_DIR}/proxy.log"
            ;;
        vllm)
            local f="${LOG_DIR}/vllm.log"
            ;;
        *)
            echo "Usage: $0 logs {proxy|vllm} [-f]" >&2
            exit 1
            ;;
    esac
    if [ ! -f "$f" ]; then
        echo "No log file at $f yet."
        if have_systemd_unit && [ "$which" = "proxy" ]; then
            echo "Try: journalctl -u ${SERVICE} -f"
        fi
        exit 1
    fi
    if [ "$follow" = "-f" ]; then
        tail -f "$f"
    else
        tail -n 100 "$f"
    fi
}

require_proxy_reachable() {
    if ! proxy_reachable; then
        echo "Proxy is not reachable at ${BASE} — start it first (./vllm-ctl.sh start)." >&2
        exit 1
    fi
}

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
    local cmd="${1:-}"
    shift || true
    case "$cmd" in
        start)         cmd_start ;;
        stop)          cmd_stop ;;
        restart)       cmd_restart ;;
        reload)        cmd_reload ;;
        status)        cmd_status ;;
        vllm-start)    cmd_vllm_start ;;
        vllm-stop)     cmd_vllm_stop ;;
        vllm-restart)  cmd_vllm_restart ;;
        logs)          cmd_logs "$@" ;;
        ""|help|-h|--help) usage ;;
        *)
            echo "Unknown command: $cmd" >&2
            usage
            exit 1
            ;;
    esac
}

main "$@"
