# ============================================================================
# vLLM Proxy OTP — Dockerfile
# ============================================================================
# Multi-stage build:
#   Stage 1 (builder): Compiles the Erlang/OTP release using rebar3
#   Stage 2 (runtime): Slim image with just the compiled release + runtime deps

# ── Stage 1: Builder ────────────────────────────────────────────────────────
FROM erlang:26-alpine AS builder

# Install build dependencies for jiffy (C NIF) and general build tools
RUN apk add --no-cache \
    build-base \
    git \
    curl \
    linux-headers

WORKDIR /build

# Copy only what's needed to fetch deps first (better layer caching)
COPY rebar.config rebar.lock* ./

# Fetch deps (cowboy, gun, jiffy)
RUN rebar3 get-deps 2>&1

# Now copy the rest of the source
COPY src/ ./src/
COPY config/ ./config/

# Build the production release with better error handling
RUN set -e && \
    echo "Starting Erlang compilation..." && \
    rebar3 compile 2>&1 && \
    echo "Compilation successful" && \
    echo "Building release..." && \
    rebar3 as prod release 2>&1 && \
    echo "Release built successfully"

# ── Stage 2: Runtime ────────────────────────────────────────────────────────
FROM erlang:26-alpine

# Minimal runtime deps
RUN apk add --no-cache curl ca-certificates tzdata

# Non-root user for security
RUN addgroup -S vllmproxy && adduser -S vllmproxy -G vllmproxy

WORKDIR /app

# Copy the compiled release from the builder stage
COPY --from=builder /build/_build/prod/rel/vllm_proxy /app

# /app/state holds the resource limits saved from the stack dashboard. It is
# created here so a fresh named volume mounted over it (proxy_state in
# docker-compose.yml) is owned by vllmproxy, unlike the root-owned /app/data.
RUN mkdir -p /app/state && \
    chown -R vllmproxy:vllmproxy /app && \
    chmod -R u+rx,g+rx /app

USER vllmproxy

# Proxy HTTP port
EXPOSE 8002

# No VOLUME for /app/releases: docker-compose.yml bind-mounts sys.config and
# vm.args into it, which needs no volume. A declared VOLUME there made Compose
# carry the OLD release's boot scripts over on every recreate. In prod
# (embedded) mode only modules in the boot script get loaded, so a module
# added in a new build (vllm_trace) was never loaded, and every request that
# called it crashed.

HEALTHCHECK --interval=15s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -sf http://127.0.0.1:8002/health || exit 1

# Start in foreground
CMD ["/app/bin/vllm_proxy", "foreground"]
