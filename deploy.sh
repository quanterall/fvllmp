#!/usr/bin/env bash
# ============================================================================
# deploy.sh — DGX Spark → the full FVLLMP stack
# ============================================================================
# Stages, in order, each verified healthy before the next starts:
#   0. Prerequisite checks (NVIDIA driver, Docker, NVIDIA Container Toolkit)
#   1. .env setup (model paths, tokens), pearl client tokens, ui-gate login
#   2. Build all images
#   3. vllm-server + vllm-embedder
#   4. Memory backends (mem0, letta, lightrag, graphiti + falkordb,
#      codebase-memory, trajrag, mqtt, and the vendor UIs)
#   5. vllm-proxy
#   6. hybrid-memory-proxy
#   7. pearl-erl
#   8. stack-dashboard and ui-gate (the login in front of every web port)
#   9. Smoke tests against every health endpoint + an embedding round-trip
#
# Usage:
#   ./deploy.sh              build the images, then start everything
#   ./deploy.sh --no-build   use images already loaded with docker load
#                            (a node from a release: installer/, docs/LAB-NODE.md)
#
# --trajrag and --embeddings are still accepted but no longer needed: both
# are always part of the stack now. --router is gone (there is no router
# service in docker-compose.yml).
#
# Safe to re-run — every stage checks current state before acting.
#
# What this script deliberately does NOT do:
#   - Install or touch the NVIDIA GPU driver itself. DGX Spark ships this
#     pre-provisioned and validated by NVIDIA; blindly reinstalling a
#     possibly-wrong version risks breaking the box. This script verifies
#     the driver works and stops with instructions if it doesn't.
#   - Start codebase-memory-mcp itself: Hermes runs it on the host, and
#     ui-gate only publishes its graph UI (port 7777).
#   - Download model weights automatically unless you confirm it — model
#     downloads are multi-GB and should be an explicit, visible step, not
#     something buried in a deploy script's output.
# ============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── Flags ─────────────────────────────────────────────────────────────────────
# --trajrag and --embeddings used to switch on optional compose profiles;
# both services always run now, so the flags are accepted and ignored.
# --router is gone: docker-compose.yml has no router service.
ENABLE_TRAJRAG=true
ENABLE_ROUTER=false
ENABLE_EMBEDDINGS=true

SKIP_BUILD=false
for arg in "$@"; do
    case "$arg" in
        --trajrag|--embeddings) ;;
        --no-build) SKIP_BUILD=true ;;
        --router)
            echo "Note: --router is no longer supported (no router service); ignoring it."
            ;;
        --help|-h)
            grep '^#' "$0" | head -40
            exit 0
            ;;
        *)
            echo "Unknown flag: $arg (see --help)"
            exit 1
            ;;
    esac
done

# No optional profiles are used any more (vllm-server-hermes, profile
# multi-agent, stays off unless started by hand).
COMPOSE_PROFILES=()

# ── Logging helpers ───────────────────────────────────────────────────────────
C_RESET='\033[0m'; C_BLUE='\033[1;34m'; C_GREEN='\033[1;32m'
C_YELLOW='\033[1;33m'; C_RED='\033[1;31m'

log()     { echo -e "${C_BLUE}[deploy]${C_RESET} $*"; }
success() { echo -e "${C_GREEN}[  ok  ]${C_RESET} $*"; }
warn()    { echo -e "${C_YELLOW}[ warn ]${C_RESET} $*"; }
fail()    { echo -e "${C_RED}[ fail ]${C_RESET} $*"; exit 1; }
section() { echo ""; echo -e "${C_BLUE}══ $* ══${C_RESET}"; }

# ── Stage 0: Prerequisite checks ─────────────────────────────────────────────
section "Stage 0 — Prerequisite checks"

if ! command -v nvidia-smi >/dev/null 2>&1; then
    fail "nvidia-smi not found. DGX Spark ships with the NVIDIA driver \
pre-installed — this script will not attempt to install it. If it's \
genuinely missing, contact NVIDIA support before proceeding; installing \
the wrong driver version can break the system."
fi
if ! nvidia-smi >/dev/null 2>&1; then
    fail "nvidia-smi found but failed to run. GPU driver may be in a bad \
state — this needs manual investigation before continuing."
fi
success "NVIDIA driver present ($(nvidia-smi --query-gpu=name --format=csv,noheader | head -1))"

if ! command -v docker >/dev/null 2>&1; then
    warn "Docker not found."
    read -rp "Install Docker now via get.docker.com? [y/N] " reply
    if [[ "$reply" =~ ^[Yy]$ ]]; then
        curl -fsSL https://get.docker.com | sh
        sudo usermod -aG docker "$USER"
        warn "Added $USER to the docker group — you may need to log out and back in \
for this to take effect. Re-run this script after doing so if the next \
command fails with a permissions error."
    else
        fail "Docker is required. Install it manually and re-run."
    fi
fi
success "Docker present ($(docker --version))"

if ! docker compose version >/dev/null 2>&1; then
    fail "docker compose (v2 plugin) not found. Install the compose plugin \
(usually 'apt install docker-compose-plugin' on recent Ubuntu) and re-run."
fi
success "Docker Compose present ($(docker compose version --short 2>/dev/null || echo 'v2'))"

# A site's own services (eagent, the code graph, ...) come from its compose
# override, docker-compose.override.yml, a link to site/<name>/: a lab node has
# none. Their stages run only when the service is defined.
has_service() { docker compose config --services 2>/dev/null | grep -qx "$1"; }
SITE_DIR=""
[[ -L docker-compose.override.yml ]] && SITE_DIR=$(dirname "$(readlink -f docker-compose.override.yml)")

if ! docker info 2>/dev/null | grep -qi nvidia; then
    warn "NVIDIA Container Toolkit doesn't appear to be configured for Docker yet."
    read -rp "Install and configure it now? [y/N] " reply
    if [[ "$reply" =~ ^[Yy]$ ]]; then
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
            | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
            | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
            | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list
        sudo apt-get update
        sudo apt-get install -y nvidia-container-toolkit
        sudo nvidia-ctk runtime configure --runtime=docker
        log "Restarting Docker to pick up the new runtime config..."
        sudo systemctl restart docker
        # systemctl restart returns before the daemon has necessarily
        # finished re-accepting connections — wait for it to actually
        # respond rather than racing straight into the GPU test below.
        for i in $(seq 1 15); do
            if docker info >/dev/null 2>&1; then break; fi
            sleep 1
        done
        if ! docker info >/dev/null 2>&1; then
            fail "Docker did not come back up after restart. Check 'sudo systemctl status docker' \
and 'sudo journalctl -u docker -n 50' for the real error."
        fi
    else
        fail "NVIDIA Container Toolkit is required for GPU passthrough into vLLM containers."
    fi
fi

# DGX Spark's GB10 is arm64 (Grace CPU) — pick a test image whose tag is
# actually published for this host's architecture and OS release rather
# than assuming an x86_64/ubuntu22.04 tag has a matching arm64 manifest.
# Detect rather than hardcode, so this doesn't silently break again on a
# different host.
HOST_ARCH="$(docker version --format '{{.Server.Arch}}' 2>/dev/null || uname -m)"
case "$HOST_ARCH" in
    arm64|aarch64) GPU_TEST_IMAGE="nvidia/cuda:12.6.0-base-ubuntu24.04" ;;
    *)             GPU_TEST_IMAGE="nvidia/cuda:12.4.0-base-ubuntu22.04" ;;
esac
# An offline install (--no-build, images from a bundle) cannot pull the CUDA
# image; the vLLM image is loaded and runs nvidia-smi just as well.
if $SKIP_BUILD && ! docker image inspect "$GPU_TEST_IMAGE" >/dev/null 2>&1; then
    GPU_TEST_IMAGE="vllm/vllm-openai:v0.26.0"
fi

log "Verifying GPU is actually reachable from inside a container using ${GPU_TEST_IMAGE} (host arch: ${HOST_ARCH})..."

# The NVIDIA Container Toolkit's OCI hook mounts
# /run/nvidia-persistenced/socket into containers if the driver's
# persistence daemon is expected to be present. On server/headless GPU
# setups (DGX Spark included) this daemon isn't always started by
# default, and its absence fails GPU container startup with a fairly
# opaque "failed to fulfil mount request" error rather than anything
# obviously pointing at nvidia-persistenced. Check and start it
# proactively rather than let that confusing error surface.
if command -v nvidia-persistenced >/dev/null 2>&1 || systemctl list-unit-files 2>/dev/null | grep -q nvidia-persistenced; then
    if ! systemctl is-active --quiet nvidia-persistenced 2>/dev/null; then
        log "nvidia-persistenced is not running — starting it (required for GPU container passthrough)..."
        if sudo systemctl enable --now nvidia-persistenced 2>/dev/null; then
            success "nvidia-persistenced started"
        else
            warn "Could not start nvidia-persistenced via systemd — trying it directly..."
            sudo mkdir -p /run/nvidia-persistenced
            sudo nvidia-persistenced --persistence-mode --user root || \
                warn "nvidia-persistenced still not running — the GPU test below may fail with a \
mount-related OCI error. See: sudo systemctl status nvidia-persistenced"
        fi
    fi
else
    warn "nvidia-persistenced not found on this system. If the GPU test below fails with \
'failed to fulfil mount request: open /run/nvidia-persistenced/socket', that daemon is \
what's missing — check whether it's part of your NVIDIA driver package."
fi

# Deliberately NOT suppressing stderr here — a swallowed error on this
# specific check is exactly what makes GPU-passthrough failures
# impossible to diagnose from the script's own output alone.
if gpu_test_output=$(docker run --rm --gpus all --entrypoint nvidia-smi "$GPU_TEST_IMAGE" 2>&1); then
    success "GPU passthrough into containers confirmed working"
else
    warn "GPU passthrough test failed. Full output below:"
    echo "----------------------------------------"
    echo "$gpu_test_output"
    echo "----------------------------------------"
    warn "If the error above mentions 'no matching manifest' or 'exec format error', \
the test image tag doesn't support this host's architecture — try a different \
CUDA base image tag manually: docker run --rm --gpus all <image> nvidia-smi"
    warn "If it mentions 'nvidia-persistenced/socket', that daemon needs to be running: \
sudo systemctl enable --now nvidia-persistenced (then re-run this script)."
    warn "If it mentions the nvidia runtime/OCI hook more generally, Docker likely still needs \
a full restart: sudo systemctl restart docker (then re-run this script)."
    fail "See the output above for the actual error."
fi

# ── Stage 1: .env setup ───────────────────────────────────────────────────────
section "Stage 1 — Environment configuration"

if [[ ! -f .env ]]; then
    log "No .env found — creating one from .env.example."
    cp .env.example .env

    read -rp "Path to your model directory on this host [/home/$USER/models]: " model_path
    model_path="${model_path:-/home/$USER/models}"
    sed -i "s#^MODEL_PATH=.*#MODEL_PATH=${model_path}#" .env

    read -rp "Main coding model directory name under that path [Qwen3-Coder-Next]: " model_name
    model_name="${model_name:-Qwen3-Coder-Next}"
    sed -i "s#^MODEL_NAME=.*#MODEL_NAME=${model_name}#" .env

    if $ENABLE_EMBEDDINGS; then
        read -rp "Embedding model directory name under that path [nomic-embed-text]: " emb_name
        emb_name="${emb_name:-nomic-embed-text}"
        sed -i "s#^EMBEDDING_MODEL_NAME=.*#EMBEDDING_MODEL_NAME=${emb_name}#" .env
    fi

    token=$(head -c 32 /dev/urandom | base64 | tr -d '=+/' | head -c 32)
    sed -i "s#^FEDERATION_TOKEN=.*#FEDERATION_TOKEN=${token}#" .env
    success "Generated a federation token (only matters if you connect peer DGX nodes later)"

    success ".env created — review it before continuing if anything above needs adjusting."
else
    log ".env already exists, leaving it as-is. Delete it and re-run to be prompted again."
fi

# Access secrets that live outside .env. Both leave existing files alone:
# pearl_token.sh init creates pearl_erl/auth/tokens.config (mode enforce) and
# an admin token in .env; ui_gate_password.sh --keep writes the ui-gate files
# from the password in .env, or a new one.
maintenance/pearl_token.sh init
if [[ ! -f ui_gate/htpasswd || ! -f ui_gate/secret.conf ]]; then
    maintenance/ui_gate_password.sh --keep
fi
success "pearl tokens: maintenance/pearl_token.sh list; ui-gate login: UI_GATE_USER / UI_GATE_PASSWORD in .env"

# Federation: this DGX's token, the (empty) peers file, the gate's token map.
maintenance/federation.sh init

# The code graph (a site's service): ENABLE_CODE_GRAPH=false in .env skips it.
# The site's own preparation (e.g. the code it indexes) is its deploy-pre.sh.
ENABLE_CODE_GRAPH=false
if has_service code-graph; then
    ENABLE_CODE_GRAPH=$(sed -n 's/^ENABLE_CODE_GRAPH=//p' .env | tail -1)
    ENABLE_CODE_GRAPH=${ENABLE_CODE_GRAPH:-true}
fi
if [[ -n "$SITE_DIR" && -x "$SITE_DIR/deploy-pre.sh" ]]; then
    ENABLE_CODE_GRAPH="$ENABLE_CODE_GRAPH" "$SITE_DIR/deploy-pre.sh" || warn "the site's deploy-pre.sh failed"
fi

# shellcheck disable=SC1091
source .env

if [[ ! -d "${MODEL_PATH}/${MODEL_NAME}" ]]; then
    warn "Model directory not found: ${MODEL_PATH}/${MODEL_NAME}"
    warn "vllm will fail to start until the model is actually there. Example:"
    warn "  huggingface-cli download Qwen/Qwen3-Coder-Next --local-dir ${MODEL_PATH}/${MODEL_NAME}"
fi

if $ENABLE_EMBEDDINGS && [[ ! -d "${MODEL_PATH}/${EMBEDDING_MODEL_NAME:-nomic-embed-text}" ]]; then
    warn "Embedding model directory not found: ${MODEL_PATH}/${EMBEDDING_MODEL_NAME:-nomic-embed-text}"
    warn "  huggingface-cli download nomic-ai/nomic-embed-text-v1.5 --local-dir ${MODEL_PATH}/${EMBEDDING_MODEL_NAME:-nomic-embed-text}"
fi

# ── Stage 1b: Resource pre-flight check ──────────────────────────────────────
section "Stage 1b — Resource pre-flight check"

TOTAL_MEM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
TOTAL_MEM_GB=$(( TOTAL_MEM_KB / 1024 / 1024 ))
log "Total system memory: ${TOTAL_MEM_GB}GiB"
log "(On unified-memory hardware like DGX Spark's GB10, this is shared between CPU and GPU — \
there is no separate VRAM pool. Every container's memory limit below competes for the SAME pool.)"

# Sum every service's mem_limit that will actually be started, given the
# selected profiles — strip the 'g'/'G' suffix from each ${VAR:-default}
# value in .env (or its default) to get a plain integer for arithmetic.
mem_gb() {
    local var="$1" default="$2"
    local val="${!var:-$default}"
    echo "${val//[gG]/}"
}

REQUESTED_GB=0
REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb VLLM_MAIN_MEM_LIMIT 64) ))
REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb VLLM_PROXY_MEM_LIMIT 2) ))
REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb HYBRID_MEMORY_PROXY_MEM_LIMIT 2) ))
REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb PEARL_ERL_MEM_LIMIT 2) ))
REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb STACK_DASHBOARD_MEM_LIMIT 1) ))
$ENABLE_EMBEDDINGS && REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb VLLM_EMBEDDER_MEM_LIMIT 8) ))
$ENABLE_ROUTER     && REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb VLLM_ROUTER_MEM_LIMIT 2) ))
$ENABLE_TRAJRAG    && REQUESTED_GB=$(( REQUESTED_GB + $(mem_gb TRAJRAG_MEM_LIMIT 4) ))

log "Sum of all container memory limits for the services being started: ${REQUESTED_GB}GiB"

# 80% threshold: leaves headroom for the OS, Docker itself, page cache,
# and anything else running on the host outside this stack. This is a
# blunt check, not a guarantee — mem_limit caps what each CONTAINER can
# use, it doesn't reserve memory in advance, so this is about avoiding a
# configuration that's set up to fail under real load, not a live
# measurement of current usage.
SAFE_THRESHOLD_GB=$(( TOTAL_MEM_GB * 80 / 100 ))
if (( REQUESTED_GB > SAFE_THRESHOLD_GB )); then
    warn "Requested memory limits (${REQUESTED_GB}GiB) exceed 80% of total system memory \
(${TOTAL_MEM_GB}GiB). On unified-memory hardware, pushing this close to the limit is exactly \
what can freeze the whole host rather than cleanly failing a single container — this is not a \
theoretical warning, it's what actually happened during earlier testing of this script."
    warn "Lower VLLM_MAIN_MEM_LIMIT (and VLLM_MAIN_GPU_UTIL / MAX_MODEL_LEN alongside it) in .env, \
or disable some of --trajrag/--router/--embeddings for this run."
    read -rp "Proceed anyway? Only do this if you understand the risk and have a way to power-cycle \
the host if it becomes unresponsive. [y/N] " reply
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
        fail "Stopped before starting any containers. Adjust .env and re-run."
    fi
    warn "Proceeding at your explicit request. Consider watching 'watch -n2 free -h' in another \
session while Stage 3 starts vllm, so you can catch memory pressure building before it becomes \
a full freeze."
else
    success "Requested memory limits (${REQUESTED_GB}GiB) fit safely within ${TOTAL_MEM_GB}GiB total \
(under the 80% threshold)"
fi

# ── Stage 2: Build ────────────────────────────────────────────────────────────
if $SKIP_BUILD; then
    # Offline install from a bundle: every image must already be loaded, or
    # compose would try to build or pull it.
    section "Stage 2 — Using loaded images (--no-build)"
    IMAGES=$(docker compose "${COMPOSE_PROFILES[@]}" config --images | sort -u)
    missing=()
    for img in $IMAGES; do
        docker image inspect "$img" >/dev/null 2>&1 || missing+=("$img")
    done
    if (( ${#missing[@]} )); then
        fail "Not loaded: ${missing[*]}. Load the release's image archives first (installer/install.sh, docs/LAB-NODE.md)."
    fi
    success "All $(echo "$IMAGES" | wc -l) images present"
else
    section "Stage 2 — Building images"
    docker compose "${COMPOSE_PROFILES[@]}" build
    success "All images built"
fi

# ── Helper: wait for a container's healthcheck to report healthy ────────────
wait_healthy() {
    local name="$1" timeout="${2:-180}" waited=0
    log "Waiting for ${name} to become healthy (timeout ${timeout}s)..."
    while (( waited < timeout )); do
        status=$(docker inspect --format='{{.State.Health.Status}}' "$name" 2>/dev/null || echo "starting")
        if [[ "$status" == "healthy" ]]; then
            success "${name} is healthy"
            return 0
        fi
        if [[ "$status" == "unhealthy" ]]; then
            warn "${name} reports unhealthy — showing recent logs:"
            docker logs --tail 40 "$name" || true
            fail "${name} failed its healthcheck. Fix the issue above and re-run deploy.sh (safe to re-run)."
        fi
        sleep 3
        waited=$((waited + 3))
    done
    warn "${name} did not become healthy within ${timeout}s — showing recent logs:"
    docker logs --tail 40 "$name" || true
    fail "${name} timed out waiting to become healthy."
}

# ── Stage 3: vLLM (+ embedder) ────────────────────────────────────────────────
section "Stage 3 — Starting vLLM"
docker compose up -d vllm-server vllm-embedder
# A cold start loads the main model's weights for several minutes.
wait_healthy vllm-server 900
wait_healthy vllm-embedder 300
# They publish on 127.0.0.1:18001/18004 now; the gate takes over 8001/8004.
cp ui_gate/servers/vllm.conf.off ui_gate/servers/vllm.conf

# ── Stage 4: memory backends ──────────────────────────────────────────────────
section "Stage 4 — Starting the memory backends"
docker compose up -d falkordb mqtt mem0 letta-server letta lightrag lightrag-ui \
    graphiti falkordb-browser codebase-memory trajrag \
    openmemory-qdrant openmemory-mcp openmemory-ui
# letta-server and the vendor UIs have no healthcheck; these do.
for svc in falkordb mqtt mem0 letta lightrag graphiti codebase-memory trajrag; do
    wait_healthy "$svc" 180
done

# OpenMemory (README, Backend UIs): its image would create a 1536-d
# collection and name OpenAI models. Create the 768-d collection first,
# then point it at the local models. Both are skipped when already done.
log "Setting up OpenMemory for the local models..."
for i in $(seq 1 30); do
    curl -sf -o /dev/null http://127.0.0.1:19110/api/v1/config/ && break
    sleep 2
done
docker exec openmemory-mcp python -c '
import json, urllib.request
base = "http://mem0_store:6333/collections/openmemory"
cols = [c["name"] for c in json.load(urllib.request.urlopen("http://mem0_store:6333/collections"))["result"]["collections"]]
if "openmemory" not in cols:
    urllib.request.urlopen(urllib.request.Request(base, json.dumps({"vectors": {"size": 768, "distance": "Cosine"}}).encode(), {"content-type": "application/json"}, method="PUT"))
' && success "OpenMemory collection: 768 dimensions" || warn "Could not create OpenMemory's collection"
curl -sf -o /dev/null -X PUT http://127.0.0.1:19110/api/v1/config/mem0/llm -H 'content-type: application/json' \
    -d '{"provider":"openai","config":{"model":"Qwen3-Coder-Next","temperature":0.1,"max_tokens":2000,"api_key":"env:OPENAI_API_KEY"}}' \
 && curl -sf -o /dev/null -X PUT http://127.0.0.1:19110/api/v1/config/mem0/embedder -H 'content-type: application/json' \
    -d '{"provider":"openai","config":{"model":"nomic-embed-text","api_key":"env:OPENAI_API_KEY"}}' \
 && success "OpenMemory uses Qwen3-Coder-Next and nomic-embed-text" || warn "Could not set OpenMemory's models"

# ── Stage 5: vllm-proxy ───────────────────────────────────────────────────────
section "Stage 5 — Starting vllm-proxy"
docker compose up -d vllm-proxy
wait_healthy vllm-proxy 90

# ── Stage 6: hybrid-memory-proxy ──────────────────────────────────────────────
section "Stage 6 — Starting hybrid-memory-proxy"
docker compose up -d hybrid-memory-proxy
wait_healthy hybrid-memory-proxy 90

# ── Stage 7: pearl-erl ────────────────────────────────────────────────────────
section "Stage 7 — Starting pearl-erl"
docker compose up -d pearl-erl
wait_healthy pearl-erl 90

# ── Stage 7b: eagent ──────────────────────────────────────────────────────────
# Adaptive agents (a site's service, at EAGENT_DIR): their model calls go through pearl
# with eagent's own token, route-only and scoped to one project per
# instance. The token and eagent's API token are created once, into .env.
EAGENT_SRC="${EAGENT_DIR:-$HOME/eagent}"
if has_service eagent && [[ -f "$EAGENT_SRC/Dockerfile" ]]; then
    section "Stage 7b — Starting eagent"
    if ! grep -q '^EAGENT_PEARL_TOKEN=' .env; then
        tok=$(maintenance/pearl_token.sh add eagent "$EAGENT_SRC/instances/*" --route-only)
        printf 'EAGENT_PEARL_TOKEN=%s\n' "$tok" >> .env
        success "pearl token for eagent created (route-only, one project per instance)"
    fi
    if ! grep -q '^EAGENT_API_TOKEN=' .env; then
        printf 'EAGENT_API_TOKEN=%s\n' "$(openssl rand -hex 32)" >> .env
        success "eagent API token created (EAGENT_API_TOKEN in .env)"
    fi
    chmod 600 .env
    docker compose up -d --build eagent
    wait_healthy eagent 180
elif has_service eagent; then
    warn "Stage 7b skipped: no eagent at $EAGENT_SRC (set EAGENT_DIR)"
fi

# ── Stage 8: stack-dashboard and ui-gate ──────────────────────────────────────
section "Stage 8 — Starting stack-dashboard, code-graph and ui-gate"
if [[ "$ENABLE_CODE_GRAPH" == true ]]; then
    docker compose up -d stack-dashboard code-graph ui-gate
    wait_healthy code-graph 90
else
    docker compose up -d stack-dashboard ui-gate
fi
wait_healthy stack-dashboard 60
# Every web port but pearl's goes through the gate from here on: the
# services themselves publish only on 127.0.0.1:1xxxx.
wait_healthy ui-gate 30

# ── Stage 9: Smoke tests ──────────────────────────────────────────────────────
section "Stage 9 — Smoke tests"

check_http() {
    local desc="$1" url="$2"
    if curl -sf "$url" >/dev/null 2>&1; then
        success "${desc}: ${url}"
    else
        warn "${desc}: ${url} — did NOT respond as expected"
    fi
}

check_http "vLLM"                 "http://localhost:8001/health"
check_http "vLLM embedder"        "http://localhost:8004/health"
check_http "vLLM Proxy"           "http://localhost:8002/health"
check_http "vLLM Proxy targets"   "http://localhost:8002/routing/targets"
check_http "vLLM Proxy projects"  "http://localhost:8002/projects"
check_http "Hybrid Memory Proxy"  "http://localhost:9000/health"
check_http "pearl-erl"            "http://localhost:8500/health"
has_service eagent && check_http "eagent" "http://localhost:9320/api/health"
check_http "mem0"                 "http://localhost:9100/health"
check_http "letta"                "http://localhost:9103/health"
check_http "lightrag"             "http://localhost:9104/health"
check_http "graphiti"             "http://localhost:9105/health"
check_http "codebase-memory"      "http://localhost:9106/health"
check_http "trajrag"              "http://localhost:7890/health"
check_http "Stack Dashboard"      "http://localhost:9200/health"

log "Checking access control..."
# pearl: /stats needs the admin token once the mode is enforce.
if printf 'header = "Authorization: Bearer %s"\n' "${PEARL_ADMIN_TOKEN:-}" |
        curl -sf -K - http://localhost:8500/stats >/dev/null 2>&1; then
    success "pearl accepts the admin token ($(maintenance/pearl_token.sh list | head -1))"
else
    warn "pearl refused PEARL_ADMIN_TOKEN from .env on /stats"
fi
# ui-gate: a client that is not on loopback must be sent to the login.
lan_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
if [[ -n "$lan_ip" ]]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://${lan_ip}:9200/" || true)
    if [[ "$code" == "302" ]]; then
        success "ui-gate asks ${lan_ip} for the login (dashboard :9200)"
    else
        warn "ui-gate answered ${lan_ip}:9200 with HTTP ${code}, expected 302 to the login"
    fi
fi

log "Testing an embedding round-trip through vllm-proxy's stateless path..."
resp=$(curl -sf -X POST http://localhost:8002/v1/embeddings \
    -H 'content-type: application/json' \
    -d '{"model":"nomic-embed-text","input":"deploy smoke test","_stateless":true}' 2>&1 || echo "FAILED")
if echo "$resp" | grep -q '"embedding"'; then
    success "Embedding round-trip works (vllm-proxy → model_registry → vllm-embedder)"
else
    warn "Embedding round-trip did not return an embedding. Check that nomic-embed-text \
is registered in vllm_proxy_otp/config/sys.config's model_registry. Response was:"
    echo "$resp"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
section "Deployment complete"

cat <<EOF

  pearl-erl                http://localhost:8500  (agents call THIS: /v1/chat/completions or /v1/messages)
  vLLM Proxy               http://localhost:8002  (/projects, /scheduler, /metrics/prometheus)
  Hybrid Memory Proxy      http://localhost:9000
  vLLM (main model)        http://localhost:8001
  vLLM embedder            http://localhost:8004
  Stack Dashboard          http://localhost:9200  (projects and limits, live traces, memory views)
  Code graph UI            http://localhost:7777  (when the site runs the code-graph service)

  From another machine every port but 8500 asks for the ui-gate login
  (UI_GATE_USER / UI_GATE_PASSWORD in .env); pearl needs a client token.
EOF

cat <<'EOF'

Next steps:
  1. Point agents at pearl-erl with a "cwd: /path/to/project" line in the
     system prompt (the project's identity) and a token from
     maintenance/pearl_token.sh add (see README.md, "Access").
  2. Set per-project limits and the global slot count on the dashboard's
     Projects page; watch requests on Tests → Live Trace.
  3. Run tests/agent_simulation.py to exercise every component (it cleans
     up after itself).
  4. docker compose logs -f <service-name>  to tail any service's logs.

Re-run this script any time — every stage checks current state first.
EOF
