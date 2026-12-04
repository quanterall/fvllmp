# ============================================================================
# hybrid_memory_proxy — Dockerfile
# ============================================================================
# Multi-stage build, same pattern as vllm_proxy_otp's Dockerfile for
# consistency across this stack's three Erlang services.
#
# Build:
#   docker build -t hybrid-memory-proxy:0.1.0 .
# ============================================================================

# ── Stage 1: Builder ────────────────────────────────────────────────────────
FROM erlang:26-alpine AS builder

RUN apk add --no-cache build-base git curl linux-headers

WORKDIR /build

COPY rebar.config rebar.lock* ./
RUN rebar3 get-deps

COPY src/ ./src/
COPY config/ ./config/

RUN rebar3 as prod release

# ── Stage 2: Runtime ────────────────────────────────────────────────────────
FROM erlang:26-alpine

RUN apk add --no-cache curl ca-certificates tzdata mosquitto-clients

RUN addgroup -S hmp && adduser -S hmp -G hmp

WORKDIR /app

COPY --from=builder /build/_build/prod/rel/hybrid_memory_proxy /app

# Fix permissions: chown first, then chmod
RUN chown -R hmp:hmp /app && \
    chmod -R u+rx,g+rx /app && \
    mkdir -p /var/lib/hybrid_memory_proxy && \
    chown -R hmp:hmp /var/lib/hybrid_memory_proxy && \
    chmod -R 755 /var/lib/hybrid_memory_proxy

USER hmp

# HTTP API (/memory/add, /memory/search, /hybrid/search, /health)
EXPOSE 9000

# task_memory's dets file needs to survive restarts — mount this as a
# named volume or bind mount, matching task_memory_dets_path in sys.config.
VOLUME ["/var/lib/hybrid_memory_proxy"]

HEALTHCHECK --interval=15s --timeout=5s --start-period=15s --retries=3 \
    CMD curl -sf http://127.0.0.1:9000/health || exit 1

CMD ["/app/bin/hybrid_memory_proxy", "foreground"]
