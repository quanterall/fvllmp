# Multi-stage Dockerfile for stack_dashboard
# Stage 1: Build environment
FROM erlang:27-alpine AS builder

WORKDIR /build

# Install build dependencies
RUN apk add --no-cache git ca-certificates

# Copy source
COPY . .

# Build the release
RUN rebar3 release

# Stage 2: Runtime environment
# Use erlang:27-alpine as runtime (not bare alpine) to ensure crypto NIF compatibility
FROM erlang:27-alpine

# python3 is here so the dashboard can run tests/agent_simulation.py
# itself — the test runner in the UI executes that same script rather
# than reimplementing the suite, so what you launch from the browser and
# what you launch from a shell are provably the same test.
RUN apk add --no-cache curl ca-certificates tini python3

WORKDIR /app

# Copy release from builder
COPY --from=builder /build/_build/default/rel/stack_dashboard ./

# Create non-root user and fix permissions
RUN addgroup -S dashboard && adduser -S dashboard -G dashboard && \
    chown -R dashboard:dashboard /app && \
    chmod -R u+rx,g+rx /app

# Create persistent data directory, and a writable place for test reports
# (the tests mount itself is read-only).
RUN mkdir -p /var/lib/stack_dashboard /var/lib/stack_dashboard/tests && \
    chown -R dashboard:dashboard /var/lib/stack_dashboard && \
    chmod -R 755 /var/lib/stack_dashboard

USER dashboard

# Expose dashboard port
EXPOSE 8080

# Set default environment
ENV NODE_NAME=stack_dashboard@127.0.0.1 \
    COOKIE=stack_dashboard

# Health check
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --retries=3 \
    CMD bin/stack_dashboard eval "case net_kernel:is_alive() of true -> init:stop(0); false -> init:stop(1) end" || exit 1

# Use tini as init to handle signals properly
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["bin/stack_dashboard", "foreground"]
