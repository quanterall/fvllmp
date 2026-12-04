# Federation & Resource Management Guide

## Overview

The vLLM Proxy now includes two major systems for enterprise multi-DGX deployments:

1. **Federation**: Distribute inference load across multiple DGX systems
2. **Resource Management**: Per-project/team quotas, limits, and allocation tracking

---

## Part 1: DGX Federation

Federation allows your proxy to offload requests to peer DGX systems when local GPU capacity is full. This enables:

- **Load balancing** across multiple DGX instances
- **Graceful degradation** — never reject requests if peer capacity available
- **Autonomous peer discovery** — polls peers every 5 seconds for availability
- **Circuit breaking** — automatically marks unreachable peers as down

### Architecture

```
DGX-A (busy, max_vllm_concurrent=2)
  ↓
  Claude Code Agent 1 → Request 1  ✓ (slot available)
  Claude Code Agent 2 → Request 2  ✓ (slot available)
  Claude Code Agent 3 → Request 3  ✗ (local full, look for peer)
                                    ↓
                          Peer Discovery: DGX-B available!
                          Forward to DGX-B on http://dgx-b:8002
                                    ↓
DGX-B (idle, 0/2 slots used)
  ↓
  vllm_federation ← preprocessed request from DGX-A
  ↓
  Local vLLM processes it
  ↓
  SSE stream back to DGX-A
  ↓
  DGX-A forwards to Claude Code Agent 3
```

### Key Principles

1. **Preprocessing always local** — the originating proxy preprocesses the request (session state, compaction, thinking blocks). Only the raw API call is forwarded.

2. **Peer-to-proxy**, not peer-to-vLLM — requests go to the peer proxy (port 8002), which validates the request and routes to its local vLLM.

3. **Token-based authentication** — all forwarded requests include `X-Proxy-Auth` header; peer validates with its `federation_own_token`.

4. **Peer respects its own limits** — the peer proxy enforces `max_vllm_concurrent` and `queue_timeout_ms` on federated requests. You can't overload a peer even with blind forwarding.

5. **No infinite loops** — forwarded requests have `X-Proxy-Preprocessed: 1` header. Peers detect this and skip re-federating (avoiding loops).

### Configuration

In `config/sys.config`:

```erlang
%% Enable federation
{federation_enabled,            true},

%% Token for peer authentication (MUST be same on all proxies in federation)
{federation_own_token,          <<"YOUR-STRONG-SECRET-TOKEN-HERE">>},

%% Only federate when local is at capacity (vs always distributing)
{federation_prefer_local,       true},

%% How often to poll peers for availability (ms)
{federation_poll_interval_ms,   5000},

%% Timeout for initial connection to peer (ms)
{federation_connect_timeout_ms, 10000},

%% List of peer proxies
{federation_peers, [
    #{
        name  => <<"dgx-b">>,
        url   => <<"http://10.0.0.2:8002">>,  %% Private VPN IP
        token => <<"YOUR-STRONG-SECRET-TOKEN-HERE">>  %% Same token
    },
    #{
        name  => <<"dgx-c">>,
        url   => <<"https://dgx-c.company.com:8002">>,  %% Internet + TLS
        token => <<"YOUR-STRONG-SECRET-TOKEN-HERE">>
    }
]},

%% Reserve some local capacity for peer requests (%)
{federation_reserve_percent,    20}  %% 20% of slots reserved for federation
```

### Peer URL Formats

**Private network (VPN, local LAN):**
```erlang
url => <<"http://10.0.0.2:8002">>    %% Simple, no TLS overhead
```

**Internet (recommended: behind nginx with TLS):**
```erlang
url => <<"https://dgx-b.company.com/vllm-proxy">>  %% TLS + auth
```

### Testing Federation

1. **Enable on one DGX**:
   ```erlang
   {federation_enabled, true},
   {federation_peers, [#{name => <<"dgx-b">>, url => <<"http://...">>}]}
   ```

2. **Check peer status** via dashboard or API:
   ```bash
   curl http://localhost:8002/federation
   ```

   Response:
   ```json
   {
     "enabled": true,
     "peers": [
       {
         "name": "dgx-b",
         "status": "available",
         "in_flight": 1,
         "max_concurrent": 2,
         "queue_depth": 0
       }
     ]
   }
   ```

3. **Trigger federation** — overload the local proxy until it forwards to peer:
   ```bash
   # Simulate 5 concurrent requests on 2-slot proxy
   for i in {1..5}; do
     curl -s -X POST http://localhost:8002/v1/messages \
       -H "Content-Type: application/json" \
       -d '{"model":"Qwen","messages":[{"role":"user","content":"hello"}]}' &
   done
   wait
   
   # Check metrics — should see federated_requests > 0
   curl http://localhost:8002/metrics | jq .stats.federated_requests
   ```

### Federation Reserve

Reserve some local capacity for peer requests. This prevents a peer from blocking because all your slots are taken:

```erlang
{federation_reserve_percent, 20}  %% 20% reserved
```

With `max_vllm_concurrent=2`:
- 20% of 2 = 0.4 → rounds up to 1 slot reserved
- Local use: 1 slot
- Peer offload: 1 slot

**Adjust via dashboard** or API:
```bash
curl -X POST http://localhost:8002/admin/federation-reserve \
  -H "Content-Type: application/json" \
  -d '{"percent": 30}'
```

---

## Part 2: Resource Management

Enforce per-project and per-team quotas to prevent resource hogging.

### Configuration

In `config/sys.config`:

```erlang
{resource_limits, #{
    %% Default quota (all projects not explicitly listed)
    default => #{
        max_tokens_per_request => 4096,      %% Hard cap per request
        max_tokens_concurrent => 8192,       %% Total tokens in flight
        max_compactions_per_session => 5,    %% Before session terminated
        max_session_uptime_minutes => 120,   %% Session lifetime
        priority => 5                         %% Default priority (1-10)
    },
    
    %% Project-specific overrides
    <<"internal_team">> => #{
        max_tokens_per_request => 2048,
        max_tokens_concurrent => 4096,
        priority => 8  %% Higher priority = gets slots first
    },
    
    <<"external_partner">> => #{
        max_tokens_per_request => 1024,
        max_tokens_concurrent => 2048,
        priority => 2  %% Lower priority = queued if full
    },
    
    %% Team-level quotas (optional, for aggregation)
    teams => #{
        <<"engineering">> => #{
            max_tokens_concurrent => 16384,
            priority => 8
        },
        <<"research">> => #{
            max_tokens_concurrent => 8192,
            priority => 6
        }
    }
}},
```

### Per-Project Limits

Apply via dashboard or API:

**Dashboard** (preferred):
1. Go to **Projects** tab
2. Click **Edit Quota** on a project card
3. Set new `max_tokens_per_request` and save

**API**:
```bash
curl -X POST http://localhost:8002/admin/project-quota \
  -H "Content-Type: application/json" \
  -d '{
    "project_key": "claude-code-internal",
    "max_tokens_per_request": 2048
  }'
```

### Enforcement

When a request exceeds limits:

| Scenario | Behavior |
|----------|----------|
| Tokens per request > max | Request capped, warning logged |
| Concurrent tokens > max | Request queued, may see 503 if timeout |
| Compactions exceeded | Session terminated, new session required |
| Uptime exceeded | Old session archived, new session required |

### Monitoring

**Get all quotas**:
```bash
curl http://localhost:8002/api/resource-stats | jq .projects
```

Response:
```json
[
  {
    "project_key": "claude-code-internal",
    "max_tokens_concurrent": 4096,
    "tokens_used": 1024,
    "percent_used": 25,
    "compactions_used": 2,
    "priority": 8
  }
]
```

---

## Part 3: Enhanced Dashboard

The new React-based dashboard provides:

### Overview Tab
- Real-time scheduler utilization (requests/capacity)
- Queue depth monitoring
- Active sessions and health indicators
- Alerts for bottlenecks

### Projects Tab
- Per-project resource cards with quota controls
- Token usage visualization
- Edit quotas without restarting proxy
- Detailed metrics table

### Federation Tab
- Peer status and availability
- Add/remove peers dynamically
- Federation reserve slider (0-50%)
- Load distribution chart

### Settings Tab
- vLLM process control (restart, logs)
- Memory backend status (TrajRAG)
- Global configuration (concurrent, timeouts)

### Accessing Dashboard

**Web UI**:
```
http://localhost:8002/dashboard
```

**JSON API** (for custom monitoring):
```bash
# Metrics summary
curl http://localhost:8002/metrics

# Prometheus format (for Grafana)
curl http://localhost:8002/metrics/prometheus

# Resource stats
curl http://localhost:8002/api/resource-stats

# Federation status
curl http://localhost:8002/federation
```

---

## Deployment Examples

### Single DGX + Federation to 2 Peers

**DGX-A (Local)**: `config/sys.config`
```erlang
{max_vllm_concurrent,       2},
{federation_enabled,        true},
{federation_prefer_local,   true},
{federation_reserve_percent, 20},
{federation_peers, [
    #{name => <<"dgx-b">>, url => <<"http://10.0.0.2:8002">>, token => Token},
    #{name => <<"dgx-c">>, url => <<"http://10.0.0.3:8002">>, token => Token}
]},
{resource_limits, #{
    default => #{
        max_tokens_per_request => 4096,
        max_tokens_concurrent => 8192,
        priority => 5
    }
}},
```

**DGX-B & DGX-C** (Peers): Same config
- Enable federation (participate in federation mesh)
- List each other as peers
- Same `federation_own_token`

### Multi-Team Setup (Internal + External)

```erlang
{resource_limits, #{
    default => #{
        max_tokens_per_request => 1024,
        max_tokens_concurrent => 2048,
        priority => 3
    },
    
    <<"internal_team_prod">> => #{
        max_tokens_per_request => 8192,
        max_tokens_concurrent => 32768,
        priority => 10  %% Highest priority
    },
    
    <<"internal_team_research">> => #{
        max_tokens_per_request => 4096,
        max_tokens_concurrent => 16384,
        priority => 7
    },
    
    <<"external_customer_a">> => #{
        max_tokens_per_request => 2048,
        max_tokens_concurrent => 4096,
        priority => 5
    },
    
    teams => #{
        <<"internal">> => #{
            max_tokens_concurrent => 50000,  %% Team-level budget
            priority => 8
        },
        <<"external">> => #{
            max_tokens_concurrent => 10000,  %% External allocation
            priority => 4
        }
    }
}},
```

---

## Troubleshooting

### Peers Not Discovered

```
vllm_federation: poll_peer status unreachable for dgx-b
```

**Check**:
1. Peer proxy is running: `systemctl status vllm-proxy`
2. URL is reachable: `curl http://10.0.0.2:8002/health`
3. Token matches on both proxies
4. Firewall allows port 8002

### Federation Requests Failing

```
vllm_federation: forward to dgx-b failed (http_error, econnrefused)
```

**Fix**:
1. Increase `federation_connect_timeout_ms` if peer is slow
2. Reduce `federation_poll_interval_ms` for faster detection of recovery
3. Check peer vLLM logs: `curl http://10.0.0.2:8002/vllm/log`

### Resource Limit Not Enforced

**Check if project override exists**:
```bash
curl http://localhost:8002/api/resource-stats | jq '.projects[] | select(.project_key=="my_project")'
```

**If missing, update via dashboard** or API.

### High Federation Latency

**Symptoms**: Requests take 2-3x longer when federated

**Causes**:
1. Network latency between DGX systems
2. Peer vLLM is slow (check KV cache, model size)
3. SSE streaming overhead (for long completions)

**Optimization**:
1. Use private VPN between DGX systems
2. Co-locate DGX systems on same rack/network
3. Monitor `/metrics/prometheus` for `federated_request_latency`

---

## Security Considerations

### Private Network (VPN, LAN)

```erlang
url => <<"http://10.0.0.2:8002">>,
token => <<"YOUR-SECRET-TOKEN">>  %% Single strong secret
```

- Simple, low overhead
- Safe if network is trusted (VPN, private LAN)
- Use strong random token: `head -c 32 /dev/urandom | base64`

### Internet Deployment

```erlang
url => <<"https://dgx-proxy.company.com/api/v1">>,
token => <<"ROTATED-SECRET-TOKEN">>
```

**Required**:
1. TLS/HTTPS (nginx reverse proxy with certificates)
2. Strong authentication token
3. Rate limiting on proxy (prevent token-guessing)
4. Rotate token periodically

**Nginx example**:
```nginx
server {
    listen 443 ssl http2;
    server_name dgx-proxy.company.com;
    ssl_certificate /etc/ssl/cert.pem;
    ssl_certificate_key /etc/ssl/key.pem;
    
    location / {
        proxy_pass http://127.0.0.1:8002;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

---

## Monitoring Federation

### Key Metrics

```bash
# Number of requests forwarded to peers
curl http://localhost:8002/metrics | jq .stats.federated_requests

# Number of federation fallbacks (peer unavailable)
curl http://localhost:8002/metrics | jq .stats.federation_fallback_to_local

# Peer list and status
curl http://localhost:8002/federation | jq .peers
```

### Prometheus Queries

```promql
# Federation requests per minute
rate(vllm_proxy_federated_requests_total[1m])

# Peer availability (1=available, 0=down)
vllm_proxy_federation_peer_available

# Federation fallback rate
rate(vllm_proxy_federation_fallback_total[5m])
```

### Grafana Dashboard

(Provided separately) — import `dashboards/federation-overview.json`

---

## Frequently Asked Questions

**Q: Can I add/remove peers without restarting?**  
A: Yes! Use dashboard or `/admin/federation-peer` API. Changes take effect on next poll (5s).

**Q: What if a peer goes down mid-request?**  
A: The request fails gracefully. Fallback to local if available, else return 503 to client.

**Q: How do I balance load between DGX-A and DGX-B equally?**  
A: Set `federation_prefer_local = false` to distribute evenly, or use similar quota weights.

**Q: Can team quotas override project quotas?**  
A: Currently no — project quotes are enforced. Team quotas are informational (future: smart pooling).

**Q: How does priority work?**  
A: Higher priority projects get scheduler slots first when queue is full. Internal > External.

---

## Next Steps

1. **Enable federation** in `sys.config` with your peer URLs
2. **Set resource limits** per team/project
3. **Test** with sample load via dashboard
4. **Monitor** federation metrics for 24-48 hours
5. **Tune** reserve percent based on observed peer utilization

---

For more details, see README.md and inline code documentation in `src/vllm_federation.erl` and `src/vllm_resource_manager.erl`.
