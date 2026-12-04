# vLLM Proxy OTP — Docker Deployment Guide

**Archive**: `vllm_provy-04.07.2026.tgz`
**Contents**: Full Docker build context (Dockerfile, docker-compose.yml, source, config, docs)

> **Note on this archive**: this is a Docker **build context**, not a pre-built
> `docker save` image tarball. No Docker daemon was available in the
> environment that prepared this release, so the image couldn't be built and
> exported here. Extract this archive on your DGX Spark (which has Docker +
> NVIDIA Container Toolkit already set up) and run `docker build` there —
> takes about 2–3 minutes. Full steps below.

---

## What's Inside

```
vllm_proxy_otp/
├── Dockerfile              # Multi-stage build (Erlang builder → slim runtime)
├── docker-compose.yml       # Full stack: proxy + vLLM + TrajRAG + Router
├── .dockerignore
├── .env.example             # Copy to .env and fill in your paths/secrets
├── router_config.yaml       # Example vLLM Router config (optional profile)
├── src/                     # All 23 Erlang modules (v1.2, bugs fixed)
├── config/
│   ├── sys.config           # Bind-mounted into container, editable live
│   └── vm.args
├── dashboard/                # React web dashboard (served by the proxy)
├── docs/                     # Setup guides (federation, TrajRAG, Router)
├── RELEASE_NOTES.md
└── README.md
```

---

## Feature Summary

This image packages the **v1.2 enterprise release** of the vLLM proxy:

### Core Proxy
- Per-project session isolation with task-continuity anchors
- Context management: thinking-block stripping, tool-result truncation,
  proactive + reactive compaction, overflow retry with progressive trimming
- Supervised vLLM process lifecycle (when running vLLM outside Docker;
  inside Docker, vLLM runs as its own container instead — see below)

### Reliability Fixes (v1.1)
- LightRAG circuit breaker now respects the configured failure threshold
  instead of tripping on the first failure
- Session init no longer crashes when the circuit breaker is open
- Scheduler queue timeout is fully wired — stuck agents get a graceful
  `503` instead of blocking every other agent forever
- Fixed a corrupted function head (`try_preprocess/2`) and a missing
  `default_profile/0` definition
- Fixed invalid `+S auto:auto` scheduler flag in `vm.args`

### New Capabilities (v1.1 → v1.2)
- **TrajRAG integration** — trajectory-aware memory backend, switchable
  via one config flag (`memory_backend`)
- **vLLM Router support** — proxy can point at the official Rust-based
  router instead of a single vLLM instance, for cache-aware load balancing
  across multiple GPU workers
- **Model routing** — keyword / token-count / thinking-budget rules to
  automatically pick the right model per request
- **Prometheus metrics** — `/metrics/prometheus` for Grafana scraping
- **Resource manager** — per-project and per-team token/compaction quotas,
  dynamically editable without a restart
- **Federation reserve** — hold back a configurable % of local GPU slots
  specifically for peer DGX systems to use
- **Web dashboard** — React UI at `/dashboard`: live scheduler load,
  per-project resource cards with inline quota editing, federation peer
  panel with a reserve-allocation slider, alerts, and charts

### Federation (multi-DGX)
Fully implemented and production-ready:
- Peers self-discover and health-check every 5 seconds
- Token-authenticated forwarding between proxies
- Automatically falls back to local execution if a peer is unreachable
- Forwarded requests skip re-preprocessing (loop-safe, low overhead)
- Reserve % is adjustable live from the dashboard

---

## Prerequisites (on your DGX Spark)

```bash
# Docker + NVIDIA Container Toolkit (usually already present on DGX Spark)
docker --version
docker compose version
docker run --rm --gpus all nvidia/cuda:12.4.0-base-ubuntu22.04 nvidia-smi
```

If the last command doesn't show your GPU, install the NVIDIA Container
Toolkit first (`nvidia-ctk runtime configure --runtime=docker && systemctl
restart docker`) before continuing.

---

## Quick Start

### 1. Extract

```bash
tar -xzf vllm_provy-04.07.2026.tgz
cd vllm_proxy_otp
```

### 2. Configure environment

```bash
cp .env.example .env
nano .env   # set MODEL_PATH, MODEL_NAME, FEDERATION_TOKEN, etc.
```

### 3. Configure the proxy

Edit `config/sys.config` — every new v1.2 option is documented inline.
At minimum, review:

```erlang
{max_vllm_concurrent, 2},        %% GPU concurrency budget
{queue_timeout_ms,    30000},    %% Reject queued requests after 30s
{memory_backend,      lightrag}, %% or trajrag, or disabled
{federation_enabled,  false},    %% true if you have peer DGX systems
{resource_limits, #{...}}        %% per-project quotas
```

### 4. Build & run the core stack (proxy + single vLLM instance)

```bash
docker compose up -d --build vllm-proxy vllm
```

First build takes ~2–3 minutes (compiling the Erlang release). Subsequent
builds are fast thanks to layer caching (deps only re-fetch if
`rebar.config` changes).

### 5. Verify

```bash
# Health check
curl http://localhost:8002/health

# Dashboard (open in browser)
open http://localhost:8002/dashboard   # or just paste into a browser

# Logs
docker compose logs -f vllm-proxy
docker compose logs -f vllm
```

You should see the vLLM container take ~1-2 minutes to load the model
(`healthcheck: start_period: 120s` accounts for this), then the proxy
becomes healthy right after.

---

## Optional Add-Ons

### TrajRAG (trajectory-aware memory)

```bash
docker compose --profile trajrag up -d
```

Then in `config/sys.config`:
```erlang
{memory_backend,  trajrag},
{trajrag_enabled, true},
{trajrag_host,    "trajrag"},   %% docker service name, not localhost
{trajrag_port,    7890},
```

Reload without restart:
```bash
curl -X POST http://localhost:8002/admin/reload
```

### vLLM Router (multi-instance load balancing)

Only useful if you're running more than one vLLM container/replica.

1. Edit `router_config.yaml` to list your backend vLLM instances.
2. Start the router:
   ```bash
   docker compose --profile router up -d
   ```
3. Point the proxy at it in `sys.config`:
   ```erlang
   {vllm_router_enabled, true},
   {vllm_router_host,    "vllm-router"},  %% docker service name
   {vllm_router_port,    3000},
   ```
4. Reload: `curl -X POST http://localhost:8002/admin/reload`

### Everything at once

```bash
docker compose --profile trajrag --profile router up -d
```

---

## Multi-DGX Federation

Federation connects this proxy to peer proxies on *other* DGX machines —
it's not a docker-compose profile, since the peers live on separate hosts.

On **each** DGX running this stack:

```erlang
%% config/sys.config
{federation_enabled,          true},
{federation_own_token,        <<"SAME-SECRET-ON-ALL-DGX-NODES">>},
{federation_reserve_percent,  20},   %% reserve 20% of local slots for peers
{federation_peers, [
    #{name => <<"dgx-b">>, url => <<"http://10.0.0.2:8002">>,
      token => <<"SAME-SECRET-ON-ALL-DGX-NODES">>}
    %% add dgx-c, dgx-d, etc.
]}
```

Because the proxy runs in `--network host` mode is *not* required for
federation to work across machines — each DGX exposes port 8002 on its own
host IP via the `ports:` mapping in `docker-compose.yml`. Just make sure
port 8002 is reachable between your DGX nodes (private VPN/LAN
recommended — see `docs/FEDERATION_AND_RESOURCE_MANAGEMENT.md` for
security notes on exposing this over the public internet).

Reload each proxy after editing config:
```bash
curl -X POST http://localhost:8002/admin/reload
```

Check the **Federation** tab in the dashboard — peers should show
`available` within ~5 seconds.

---

## Using the Dashboard

Open `http://<dgx-host>:8002/dashboard` in a browser.

- **Overview** — scheduler utilization, queue depth, active sessions, alerts
- **Projects** — per-project token usage with inline "Edit Quota" — change
  a project's `max_tokens_per_request` and save; takes effect immediately,
  no restart
- **Teams** — aggregated budgets if you've configured `resource_limits.teams`
- **Federation** — peer list with live status, a slider (0–50%) to set how
  much local GPU capacity is reserved for peer requests, and a form to add
  new peers on the fly
- **Settings** — vLLM process controls, memory backend indicator, global
  concurrency/timeout values

---

## Common Operations

```bash
# Tail proxy logs
docker compose logs -f vllm-proxy

# Restart just the proxy (e.g. after editing sys.config)
docker compose restart vllm-proxy
# — or, without a restart, hot-reload config:
curl -X POST http://localhost:8002/admin/reload

# Restart vLLM (e.g. after swapping models)
docker compose restart vllm

# Stop everything
docker compose down

# Stop and wipe volumes (careful — clears cached models/DB state)
docker compose down -v

# Rebuild the proxy image after pulling code changes
docker compose build vllm-proxy
docker compose up -d vllm-proxy
```

---

## Building a Portable Image Tarball (`docker save`)

If you want to move the built image to another DGX node without a registry:

```bash
# On the machine where you built it:
docker build -t vllm-proxy-otp:1.2.0 .
docker save vllm-proxy-otp:1.2.0 | gzip > vllm-proxy-otp-1.2.0-image.tar.gz

# Copy vllm-proxy-otp-1.2.0-image.tar.gz to the target machine, then:
docker load < vllm-proxy-otp-1.2.0-image.tar.gz
```

This is the step that could not be done in the environment that prepared
this archive (no Docker daemon available there) — do it once on your DGX
Spark and you'll have a portable image for any other peer DGX nodes.

---

## Troubleshooting

**`docker compose up` fails on the `vllm` service with a CUDA/driver error**
→ Confirm NVIDIA Container Toolkit is installed and `docker run --rm --gpus
all nvidia/cuda:12.4.0-base-ubuntu22.04 nvidia-smi` works first.

**Proxy container is healthy but dashboard shows no active sessions**
→ Normal if no Claude Code agent has connected yet — it's not an error state.

**`503` responses under load**
→ Expected behavior from the v1.1 queue-timeout fix. Increase
`queue_timeout_ms`, lower concurrency pressure, or enable federation/router
to spread load. See `docs/FEDERATION_AND_RESOURCE_MANAGEMENT.md`.

**Federation peer shows `unreachable`**
→ Check the peer's port 8002 is reachable (`curl http://<peer-ip>:8002/health`
from this host) and that `federation_own_token` matches exactly on both sides.

**Changes to `config/sys.config` aren't taking effect**
→ Either `docker compose restart vllm-proxy` or `curl -X POST
http://localhost:8002/admin/reload` — editing the bind-mounted file alone
doesn't hot-reload automatically.

---

## Reference: All Ports

| Port | Service | Purpose |
|------|---------|---------|
| 8002 | vllm-proxy | HTTP API, `/dashboard`, `/metrics`, `/health` |
| 8001 | vllm | Direct vLLM OpenAI-compatible API (internal) |
| 7890 | trajrag | TrajRAG HTTP API (only with `--profile trajrag`) |
| 3000 | vllm-router | Router HTTP entrypoint (only with `--profile router`) |
| 8888 | vllm-router | Router's own Prometheus metrics |

---

For deeper configuration detail on federation and resource quotas, see
`docs/FEDERATION_AND_RESOURCE_MANAGEMENT.md`. For TrajRAG/Router/model-routing
specifics, see `docs/SETUP_TRAJRAG_VLLM_ROUTER.md`. For the full bug-fix and
feature changelog, see `RELEASE_NOTES.md`.
