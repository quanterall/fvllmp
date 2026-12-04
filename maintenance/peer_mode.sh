#!/usr/bin/env bash
# What a peer DGX is for, said once and kept: FVLLMP (its models serve the
# federation) or ComfyUI (the memory is lent to image work, the models stay
# down on purpose).
#
# Why: twice (2026-10-12 and 10-18) DGX-B's models were stopped for ComfyUI
# and stayed down for 6 and 12 days, while every image request failed. A
# stop that nobody records looks the same as a crash, and fedwatch could
# only say "unreachable". The mode makes the intention explicit, and lets
# fedwatch bring the models back when they are meant to run.
#
#   maintenance/peer_mode.sh status  [host]   mode, the four services, free memory
#   maintenance/peer_mode.sh comfyui [host]   stop the models (proxy first), record the mode
#   maintenance/peer_mode.sh fvllmp  [host]   record the mode, then start the models
#   maintenance/peer_mode.sh start   [host]   start what is stopped, if the mode is fvllmp
#
# The mode lives on the peer, ~/.local/state/fvllmp/mode (no file = fvllmp:
# the stack is the peer's default job). Starting is one service at a time,
# each waited for until healthy (embedder and vision about a minute each;
# the coder about 25 minutes, mostly reading 40 weight shards), and only
# when the peer has the memory that service takes free — vLLM measures what
# is free when it starts, and the three models take about 0.93 of DGX-B's
# 121 GB (--gpu-memory-utilization 0.15, 0.08 and 0.70).
set -euo pipefail
cd "$(dirname "$0")/.."
CMD=${1:-status}
HOST=${2:?usage: peer_mode.sh <mode> <peer SSH host>}
ORDER="vllm-embedder vllm-server-vision vllm-server vllm-proxy"
# GB each needs free to start: its share of the memory, plus a margin.
declare -A NEED=([vllm-embedder]=20 [vllm-server-vision]=12 [vllm-server]=88 [vllm-proxy]=1)
MODE_FILE='~/.local/state/fvllmp/mode'

peer() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "$@"; }
mode() { peer "cat $MODE_FILE 2>/dev/null || echo fvllmp"; }
state() { peer "docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' $1 2>/dev/null || echo missing"; }
free_gb() { peer "awk '/MemAvailable/ {print int(\$2/1048576)}' /proc/meminfo"; }

case "$CMD" in
status)
    echo "peer $HOST: mode $(mode), $(free_gb) GB available"
    for s in $ORDER; do echo "  $s: $(state "$s")"; done
    ;;
comfyui)
    peer "mkdir -p ~/.local/state/fvllmp && echo comfyui > $MODE_FILE"
    for s in vllm-proxy vllm-server vllm-server-vision vllm-embedder; do
        peer docker stop "$s" >/dev/null && echo "$s stopped"
    done
    echo "peer $HOST: mode comfyui — the models stay down until 'peer_mode.sh fvllmp'."
    ;;
fvllmp)
    peer "mkdir -p ~/.local/state/fvllmp && echo fvllmp > $MODE_FILE"
    exec "$0" start "$HOST"
    ;;
start)
    [[ "$(mode)" == fvllmp ]] || { echo "peer $HOST is in mode $(mode): not starting anything."; exit 3; }
    for s in $ORDER; do
        st=$(state "$s")
        [[ "$st" == "running healthy" ]] && continue
        if [[ "$st" != running* ]]; then
            free=$(free_gb)
            (( free >= NEED[$s] )) || { echo "not starting $s: $free GB available on $HOST, it needs ${NEED[$s]} (is something else holding the memory?)"; exit 4; }
            peer docker start "$s" >/dev/null
            echo "$s started"
        fi
        for _ in $(seq 360); do   # up to 30 minutes per service
            st=$(state "$s")
            [[ "$st" == "running healthy" ]] && break
            [[ "$st" == running* ]] || { echo "$s stopped while starting ($st): see 'docker logs $s' on $HOST"; exit 5; }
            sleep 5
        done
        [[ "$st" == "running healthy" ]] || { echo "$s not healthy after 30 minutes"; exit 6; }
        echo "$s healthy"
    done
    echo "peer $HOST: all four running"
    ;;
*)
    sed -n '2,22p' "$0"; exit 2 ;;
esac
