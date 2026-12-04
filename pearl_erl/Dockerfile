# ============================================================================
# pearl_erl (erlang-pearl) — Dockerfile
# ============================================================================
# Multi-stage build, same pattern as vllm_proxy_otp / hybrid_memory_proxy
# for consistency across this stack's three Erlang services.
#
# Build:
#   docker build -t pearl-erl:0.1.0 .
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

RUN apk add --no-cache curl ca-certificates tzdata

RUN addgroup -S pearl && adduser -S pearl -G pearl

WORKDIR /app

COPY --from=builder /build/_build/prod/rel/pearl_erl /app

# Fix permissions: chown first, then chmod
RUN chown -R pearl:pearl /app && \
    chmod -R u+rx,g+rx /app

USER pearl

# HTTP API (/route, /health, /stats, /admin/reload)
EXPOSE 8500

HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
    CMD curl -sf http://127.0.0.1:8500/health || exit 1

CMD ["/app/bin/pearl_erl", "foreground"]
