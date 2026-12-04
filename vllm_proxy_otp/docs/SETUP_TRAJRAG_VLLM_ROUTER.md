# TrajRAG + vLLM Router Setup Guide

This guide covers deploying TrajRAG (the default memory backend) and,
optionally, vLLM Router (load-balancing) alongside the vLLM proxy.

---

## TrajRAG: Trajectory-Aware Memory (Default Backend)

TrajRAG is the proxy's default and only memory backend. It's purpose-built
for long-running agent workflows — instead of storing generic text
chunks, it maintains:

- **Agent trajectories**: step-by-step execution traces
- **Tool calls and results**: structured action logs
- **Task progress**: current state and completed steps
- **Better recall**: queries return "what did we do on this task" not "documents with these keywords"

### Benefits for Claude Code Agents

- **Continuity**: agent remembers multi-step workflows across sessions
- **Noise reduction**: tool results don't clutter the semantic index
- **Efficiency**: trajectories cluster naturally by task
- **Context quality**: retrieved context is actionable, not informational

### Installation

#### Option 1: Python Package (Recommended)

```bash
# Install TrajRAG from PyPI (when available)
pip install trajrag

# Or from source
git clone https://github.com/... trajrag
cd trajrag
pip install -e .
```

#### Option 2: Docker

```bash
docker run -p 7890:7890 \
  -e TRAJRAG_PORT=7890 \
  trajrag:latest
```

### Starting TrajRAG Server

```bash
# Standalone server (HTTP API on port 7890)
trajrag serve --port 7890 --host 0.0.0.0

# With custom storage backend
trajrag serve --port 7890 \
  --backend sqlite \
  --db-path /data/trajrag.db
```

### Configuration (already the default)

`config/sys.config` ships with TrajRAG enabled out of the box:

```erlang
    {memory_backend,          trajrag},
    {trajrag_enabled,         true},
    {trajrag_host,            "127.0.0.1"},   %% or "trajrag" in docker-compose
    {trajrag_port,            7890},
    {trajrag_max_steps,       20},             %% Max trajectory steps to retrieve
```

You only need to touch this if you're pointing at a non-default host/port,
or want to disable memory entirely with `{memory_backend, disabled}`.

### API Endpoints (What the Proxy Uses)

The proxy calls:

- `POST /health` — health check
- `POST /query` — retrieve trajectory context for a project
  ```json
  {
    "project_key": "my-project",
    "max_steps": 20,
    "include_outputs": true
  }
  ```
- `POST /insert` — store trajectory steps
  ```json
  {
    "project_key": "my-project",
    "task_description": "Implement feature X",
    "steps": [
      {
        "step_number": 1,
        "action": "wrote file main.erl",
        "tool": "write",
        "input": "...",
        "output": "OK",
        "success": true
      }
    ]
  }
  ```

---

## vLLM Router: High-Performance Load Balancing

vLLM Router is the official Rust-based load balancer from the vLLM
project. **It runs as its own separate process/container — this proxy
does not start, stop, or supervise it.** The proxy only needs to know
where it's listening (`vllm_router_host`/`vllm_router_port`) and forwards
inference requests there instead of talking to vLLM directly. You run the
router yourself (see "Installation" below, or the `router` profile in
`docker-compose.yml`), the same way you'd run vLLM itself.

It provides:

- **Cache-aware routing**: keeps KV cache hot across requests
- **Consistent hashing**: same prompt → same GPU for better cache hits
- **Load balancing**: round-robin, power-of-two, etc.
- **Circuit breakers**: automatic failover on unreachable workers
- **Minimal overhead**: Rust implementation, <1ms latency overhead

### When to Use vLLM Router

Use vLLM Router if you have:

- **Multiple vLLM instances** (scaling beyond one GPU/DGX)
- **Long context windows** (KV cache is scarce, cache reuse matters)
- **High throughput** (>10 concurrent requests)
- **Multiple model replicas** (a/b testing different models)

If running single vLLM on DGX Spark: **optional** (proxy works fine alone).

### Installation

#### From Source (Recommended on DGX)

```bash
cd /opt
git clone https://github.com/vllm-project/vllm.git
cd vllm/router

# Install Rust (if not present)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh

# Build router
cargo build --release

# Binary will be at ./target/release/vllm-router
```

#### From Pre-built Binary

```bash
# Download latest release
wget https://github.com/vllm-project/vllm/releases/download/router-v0.x.x/vllm-router-linux-amd64
chmod +x vllm-router-linux-amd64
sudo mv vllm-router-linux-amd64 /usr/local/bin/vllm-router
```

### Configuring vLLM Router

Create `router_config.yaml`:

```yaml
# Listen on port 3000 (proxy forwards to this)
listen_addr: "0.0.0.0:3000"

# Backend vLLM instances
backends:
  - name: "spark-vllm-1"
    url: "http://127.0.0.1:8001"
    weight: 1.0
    # Max concurrent requests to this backend
    max_concurrent: 2

# Cache-aware routing (best for long-context coding)
load_balancing: "cache_aware"  # or: consistent_hash, round_robin, power_of_two

# Prefill/decode disaggregation (advanced)
# prefill_endpoints:
#   - "http://127.0.0.1:8003"

# Metrics endpoint for monitoring
metrics_addr: "0.0.0.0:8888"

# Timeout settings (ms)
request_timeout: 300000
connect_timeout: 5000

# Health checks
health_check_interval: 10  # seconds
health_check_timeout: 2000  # ms
```

### Starting vLLM Router

```bash
# Standalone
vllm-router --config router_config.yaml

# Or with environment overrides
VLLM_ROUTER_CONFIG=router_config.yaml \
VLLM_ROUTER_LISTEN_ADDR=0.0.0.0:3000 \
vllm-router

# Systemd service (see examples/vllm-router.service)
systemctl start vllm-router
```

### Enabling in Proxy Config

Update `config/sys.config`:

```erlang
    %% Enable vLLM Router instead of direct vLLM
    {vllm_router_enabled,     true},
    {vllm_router_host,        "127.0.0.1"},
    {vllm_router_port,        3000},
```

The proxy will now forward all requests to the router at `http://127.0.0.1:3000` instead of directly to vLLM.

---

## External Model Routing: Passthrough, Not a Rule Engine

Model/endpoint selection is decided **outside** this proxy, by a separate
routing service you control (e.g. a lightweight Perl service that inspects
the request and decides which model/GPU it should go to). The proxy does
**not** run its own keyword/token-count rule engine — it only reads the
routing decision the external service already made and forwards
accordingly. This keeps the proxy simple and keeps all routing policy in
one place (your external router), instead of split across two systems.

### How It Works

1. Your external router receives (or intercepts) the request before it
   reaches this proxy, decides which vLLM/model instance should serve it,
   and adds one field to the JSON body:
   ```json
   {
     "model": "Qwen3.6-Coder-Next",
     "_route_endpoint": "http://127.0.0.1:8003",
     "messages": [...]
   }
   ```
2. This proxy reads `_route_endpoint` (field name configurable), strips it
   from the request before forwarding — vLLM never sees it — and sends the
   request straight to that host:port instead of the default
   `vllm_host`/`vllm_port` (or vLLM Router, if enabled).
3. If the field is absent, or `external_routing_enabled` is `false`, the
   request goes to the normal default endpoint. Nothing breaks if the
   external router isn't in the picture yet.

### Enabling in Proxy Config

```erlang
    {external_routing_enabled, true},
    {external_routing_field,   <<"_route_endpoint">>},  %% or whatever your
                                                        %% router uses
```

### What This Proxy Does NOT Do

- No keyword matching, no token-count thresholds, no priority rules
- No knowledge of which models exist or what they're good at
- No load-based model selection

All of that policy lives in your external routing service. This proxy's
only job is: read the field, strip it, forward to that address, retry/
compact/trim exactly as it would for any other request.

### Monitoring

Each forwarded request logs its resolved target at `notice` level
(`vllm_request: external router set target ...`) so you can confirm
routing decisions are being read correctly. `/metrics` and `/dashboard`
report request counts and latency as usual, regardless of which endpoint
a given request was routed to.

---

## Resource Limits: Per-Agent Throttling

Prevent runaway agents from consuming the GPU indefinitely:

```erlang
    {resource_limits, #{
        %% Default limits (all projects)
        default => #{
            max_tokens_per_request => 4096,
            max_compactions_per_session => 5,
            max_session_uptime_minutes => 120,
            max_concurrent_per_project => 2
        },
        
        %% Project-specific overrides
        "test_project" => #{
            max_tokens_per_request => 2048,
            max_compactions_per_session => 2,
            max_session_uptime_minutes => 30
        }
    }},
```

Violations trigger:

- **Token overage**: request capped and warning logged
- **Compaction limit**: session terminated gracefully
- **Uptime limit**: old session archived and new session required
- **Concurrency limit**: requests queued with backpressure

---

## Monitoring Dashboard

Three monitoring endpoints:

### `/dashboard`

Visual dashboard — browser-friendly HTML with real-time metrics.

```
http://localhost:8002/dashboard
```

Shows:
- vLLM process status, uptime, restart count
- Proxy stats (requests, compactions, crashes)
- Active sessions with token usage and idle time
- Scheduler queue depth and federation status
- vLLM logs (last 50 lines)

### `/metrics`

JSON metrics for programmatic access:

```bash
curl http://localhost:8002/metrics | jq
```

Returns: stats, scheduler status, session count, memory backend, etc.

### `/metrics/prometheus`

Prometheus-format metrics for Grafana scraping:

```bash
curl http://localhost:8002/metrics/prometheus
```

Can be scraped by Prometheus:

```yaml
scrape_configs:
  - job_name: 'vllm_proxy'
    static_configs:
      - targets: ['localhost:8002']
    metrics_path: '/metrics/prometheus'
    scrape_interval: 15s
```

Then visualized in Grafana dashboards.

---

## Complete Deployment Example

### Start All Services (DGX Spark)

```bash
#!/bin/bash

# 1. Start TrajRAG (optional, if using trajrag)
# trajrag serve --port 7890 &
# sleep 2

# 2. Start vLLM (direct or via router)
# Direct:
vllm serve /home/fvllmp/models/qwen3-coder-next \
  --port 8001 \
  --dtype bfloat16 \
  --gpu-memory-utilization 0.95 \
  --enable-prefix-caching \
  --enable-chunked-prefill &

# Or via router (start vLLM first):
sleep 5
vllm-router --config router_config.yaml &

# 3. Start proxy
cd vllm_proxy_otp
./release.sh
# (or) rebar3 shell
# (or) systemctl start vllm-proxy

sleep 3
echo "All services running:"
echo "  vLLM:     http://127.0.0.1:8001"
echo "  Router:   http://127.0.0.1:3000  (if enabled)"
echo "  Proxy:    http://127.0.0.1:8002"
echo "  Dashboard: http://127.0.0.1:8002/dashboard"
```

### Check Health

```bash
curl http://127.0.0.1:8002/health
curl http://127.0.0.1:8002/metrics | jq .
curl http://127.0.0.1:8002/dashboard  # Open in browser
```

---

## Troubleshooting

### TrajRAG Connection Issues

```
vllm_trajrag: health check failed, skipping query: {error, {http_error, connect_refused}}
```

**Fix**: Ensure TrajRAG server is running on correct host/port:

```bash
curl http://127.0.0.1:7890/health
```

### vLLM Router 404 Errors

```
{error, {http_status, 404}}
```

**Fix**: Ensure vLLM is running on the backend URL configured in `router_config.yaml`:

```bash
curl http://127.0.0.1:8001/health
```

### External Routing Not Taking Effect

Check that:

1. `{external_routing_enabled, true}` in `sys.config`
2. Your external router is actually setting the field named in
   `external_routing_field` (default `_route_endpoint`) on the request
   JSON *before* it reaches this proxy
3. The proxy log shows `vllm_request: external router set target ...` for
   the request — if you don't see this line, the field wasn't present or
   `external_routing_enabled` is still `false`
4. The endpoint value is a valid URL (`http://host:port`) — malformed
   values are logged as a warning and the request falls back to the
   default endpoint rather than failing

### Scheduler Queue Timeouts (503 Responses)

If you see many 503 errors:

1. Increase `{queue_timeout_ms, ...}` — give more time for slots to open
2. Decrease `{max_vllm_concurrent, ...}` — reduce pressure
3. Enable `{vllm_router_enabled, true}` — distribute across multiple workers

---

## Next Steps

1. **Test TrajRAG**: enable and run a multi-session agent workflow
2. **Set up vLLM Router**: if scaling beyond one GPU
3. **Enable model routing**: if you have multiple models
4. **Configure Grafana**: scrape `/metrics/prometheus` for dashboards
5. **Monitor**: check `/dashboard` and logs for issues

For questions, see the main `README.md` and inline code documentation.
