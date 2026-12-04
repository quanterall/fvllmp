# Stack Dashboard

Unified monitoring and control dashboard for the DGX Spark AI infrastructure stack.

## Overview

`stack_dashboard` is the 4th and final Erlang/OTP service in the stack. It provides:

1. **Single-page HTML dashboard** — Live status, metrics, and control buttons
2. **Server-side proxy** — Avoids CORS issues by routing requests from the browser to all three backend services (vllm_proxy, hybrid_memory_proxy, pearl_erl)
3. **Zero external dependencies** — Pure Erlang/OTP, no Node.js, no React build step

## Architecture

```
Browser
  ↓
stack_dashboard:8080 (Cowboy HTTP server)
  │
  ├─→ GET / ............................ Single-page dashboard HTML
  ├─→ GET /health ...................... Readiness probe
  └─→ POST /api/proxy .................. Server-side proxy to all three services
       ↓
       ├─→ vllm_proxy:8002 ............ LLM inference status & control
       ├─→ hybrid_memory_proxy:9000 ... Memory backend status & reload
       └─→ pearl_erl:8500 ............. Router status & cache refresh
```

## Building & Running

### Local (with rebar3)

```bash
cd stack_dashboard
rebar3 compile
rebar3 shell
```

In the Erlang shell:
```erlang
application:start(stack_dashboard).
```

Then visit: **http://localhost:8080**

### Docker

```bash
docker build -t stack-dashboard:0.1.0 .
docker run -p 8080:8080 \
  -e VLLM_PROXY_URL=http://localhost:8002 \
  -e HYBRID_MEMORY_PROXY_URL=http://localhost:9000 \
  -e PEARL_ERL_URL=http://localhost:8500 \
  stack-dashboard:0.1.0
```

### Docker Compose (full stack)

```bash
cd dgx-spark
./deploy.sh
# or
docker compose up -d stack-dashboard
```

Stack Dashboard starts automatically as **Stage 8** (after pearl-erl is healthy).

## API Reference

### GET /

**Response:** Single-page HTML dashboard (200)

Interactive UI with:
- Service status cards (color-coded: UP/DOWN/DEGRADED)
- Live metrics from each service
- Control buttons:
  - vLLM: Restart, Check Status
  - Memory Proxy: Reload Config, Check Status
  - Pearl: Refresh Cache, Check Status
- Auto-refresh every 10 seconds

### GET /health

**Response:**
```json
{
  "status": "healthy|degraded|dashboard_down",
  "service": "stack_dashboard"
}
```

Used by Docker healthcheck and orchestration tools.

### POST /api/proxy

**Request Body:**
```json
{
  "service": "vllm_proxy|hybrid_memory_proxy|pearl_erl",
  "path": "/health",
  "method": "GET|POST",
  "body": {...}  // optional for POST
}
```

**Response:** Proxied response from the target service (200 if successful, 502 if target unreachable)

**Example:**
```bash
curl -X POST http://localhost:8080/api/proxy \
  -H 'Content-Type: application/json' \
  -d '{
    "service": "hybrid_memory_proxy",
    "path": "/admin/reload",
    "method": "POST"
  }'
```

## Configuration

### Environment Variables (Docker)

Set via `-e` flags or `docker-compose.yml`:

| Variable | Default | Purpose |
|----------|---------|---------|
| `VLLM_PROXY_URL` | `http://localhost:8002` | vLLM Proxy backend |
| `HYBRID_MEMORY_PROXY_URL` | `http://localhost:9000` | Memory Proxy backend |
| `PEARL_ERL_URL` | `http://localhost:8500` | Pearl Router backend |
| `TZ` | `Europe/Sofia` | Timezone for logs |

### Erlang sys.config

File: `config/sys.config`

```erlang
[
    {stack_dashboard, [
        {http_port, 8080},
        {vllm_proxy_url, "http://localhost:8002"},
        {hybrid_memory_proxy_url, "http://localhost:9000"},
        {pearl_erl_url, "http://localhost:8500"}
    ]}
].
```

Defaults are hardcoded; override via environment variables (Docker) or application:set_env/3 (Erlang).

## Metrics Displayed

### vLLM Proxy Card
- **Status** — UP/DOWN/DEGRADED
- **Context Usage** — Current / Max tokens
- **Queue Depth** — Pending requests
- **Buttons** — Restart, Check Status

### Hybrid Memory Proxy Card
- **Status** — UP/DOWN/DEGRADED
- **Backends** — Count of configured memory backends
- **Task Memory** — Records in cross-session task store
- **Buttons** — Reload Config, Check Status

### Pearl Router Card
- **Status** — UP/DOWN/DEGRADED
- **Active Agents** — Concurrent routing targets
- **Uptime** — Time since service start
- **Buttons** — Refresh Cache, Check Status

## Control Functions

### Restart vLLM
Sends `POST /admin/restart` to vllm_proxy. Confirms before execution (interrupts in-flight requests).

### Reload Hybrid Memory Config
Sends `POST /admin/reload` to hybrid_memory_proxy. Re-reads backend URLs from `application:get_env/2` with zero downtime.

### Refresh Pearl Cache
Sends `POST /admin/refresh-cache` to pearl_erl. Refreshes the semantic router's classification cache.

## Design Notes

### Why Server-Side Proxy?

A browser dashboard at `localhost:8080` cannot directly call services on `localhost:8002`, `localhost:9000`, `localhost:8500` due to CORS (Cross-Origin Resource Sharing) restrictions. Instead:

1. Browser calls `localhost:8080/api/proxy` (same origin)
2. Dashboard server proxies the request to the real backend
3. Backend response comes back to the browser

This avoids the need to:
- Disable CORS on all three services (security risk)
- Deploy separate CORS proxies (complexity)
- Serve the dashboard from each service individually (maintenance burden)

### Memory Usage

Stack Dashboard is stateless and lightweight (~50MB):
- No LLM inference (no GPU needed)
- No data persistence (requests are transient)
- Threshold: `mem_limit: 1g` (defaults to 1GiB, easily configurable)

### Health Check

The service reports `healthy` only if all three backends respond to `/health` within 5 seconds. If any backend is down, the dashboard reports `degraded` but remains operational (you can still browse and retry manually).

## Logs

```bash
# Docker
docker logs -f stack-dashboard

# Within compose stack
docker compose logs -f stack-dashboard
```

Logs show:
- Startup/shutdown events
- HTTP server port binding
- Proxy request details (service, path, response status)
- Any backend connectivity issues

## Troubleshooting

### Dashboard Won't Load
1. Check Docker logs: `docker logs stack-dashboard`
2. Verify the three backend services are healthy: `curl http://localhost:8002/health`, etc.
3. Confirm port 8080 is not already in use: `lsof -i :8080`

### Control Buttons Return Errors
1. Ensure the target service is running and healthy.
2. Check that the correct path is being called:
   - vLLM restart: `POST /admin/restart` on vllm_proxy
   - Memory reload: `POST /admin/reload` on hybrid_memory_proxy
   - Pearl refresh: `POST /admin/refresh-cache` on pearl_erl
3. Review the proxy logs: `docker logs stack-dashboard` for details.

### Auto-Refresh Not Working
The dashboard automatically fetches new metrics every 10 seconds. If metrics are stale:
1. Click "Refresh All" button manually.
2. Check the "Last updated" timestamp at the bottom.
3. Review browser console for JavaScript errors (F12 Developer Tools).

## Architecture Details

### HTTP Handler (`stack_dashboard_http.erl`)

- **start_link/0** — Starts the Cowboy listener on the configured port
- **dispatch_routes/0** — Defines the three HTTP routes
- **init/2** — Cowboy 2.x entry point, dispatches to handlers
- **handle_index/1** — Serves the dashboard HTML
- **handle_health/1** — Reports dashboard health
- **handle_api_proxy/2** — Routes browser requests to backend services
- **proxy_request/4** — Executes the actual HTTP call to a backend service
- **dashboard_html/0** — Inline single-page app (HTML + JS + CSS)

### Supervisor (`stack_dashboard_sup.erl`)

Simple one_for_one strategy:
- Restarts the HTTP listener if it crashes
- No other child processes (dashboard is stateless)

### OTP Application (`stack_dashboard_app.erl`)

Standard application callback — starts the supervisor on application startup.

## Future Enhancements

- Persistent metrics storage (InfluxDB-backed time series)
- Historical graphs (usage trends, latency distribution)
- Real-time alerts (service down, queue overflow)
- Authentication layer (OAuth2 / JWT)
- Dark/light theme toggle
- Configurable dashboard layout (drag-and-drop cards)
- WebSocket support for true real-time updates (vs. polling)

## License

Same as the DGX Spark stack — see root LICENSE file.
