# Design B: External Semantic Routing (erlang-pearl) — Integration Contract

This document is the contract between `vllm_proxy` and the external
semantic router ("erlang-pearl", built separately in Erlang/OTP). It
defines exactly what each side owns, what fields cross the wire, and what
each side must never do.

## Division of responsibility

| Concern | Owner |
|---|---|
| Classify request intent (which memory type, which model type) | **pearl** (its own small LLM) |
| Retrieve/augment memory context (mem0, graphiti, letta, lightrag via `hybrid_memory_proxy`) | **pearl** |
| Pick a model **name** from what's available | **pearl** |
| Know **where** a model is hosted (host:port, replicas) | **vllm_proxy** |
| GPU concurrency / admission control | **vllm_proxy** (`vllm_scheduler`) |
| Multi-DGX load distribution | **vllm_proxy** (`vllm_federation`) |
| Per-project/team quotas | **vllm_proxy** (`vllm_resource_manager`) |
| TrajRAG session-continuity memory (task anchor, trajectory) | **vllm_proxy** (unchanged — stays in the proxy regardless of pearl) |

Pearl never sees or decides topology. The proxy never classifies intent or
touches mem0/graphiti/letta/lightrag directly.

## Flow

```
Agent (Claude Code, Hermes, ...)
   │
   ▼
erlang-pearl
   ├─ 1. classify request (small LLM): memory type? model type?
   ├─ 2. query hybrid_memory_proxy for relevant memory, inject as context
   ├─ 3. GET http://vllm-proxy:8002/routing/targets  → available model names + load
   ├─ 4. pick a model NAME from that list (never a host:port)
   └─ 5. forward the (now memory-augmented) request to vllm_proxy, with:
          "model": "<chosen-name>"
          "_memory_preaugmented": true
   ▼
vllm_proxy
   ├─ resolve "model" name -> concrete endpoint via model_registry
   ├─ skip its own TrajRAG lookup (request already pre-augmented)
   ├─ still re-injects the task-continuity anchor every turn (cheap, unrelated to pearl)
   ├─ scheduler admission, compaction, retry — exactly as for any request
   └─ federation fallback to a peer DGX if local capacity is exhausted
```

## Wire contract

### 1. Discovery — `GET /routing/targets`

Pearl calls this before routing a request, to see what model names exist
and get a coarse load signal.

```bash
curl http://vllm-proxy:8002/routing/targets
```

```json
{
  "targets": [
    {"model": "qwen3-coder-next", "endpoint": "http://127.0.0.1:8001"},
    {"model": "glm-reasoning",    "endpoint": "http://10.0.0.5:8002"}
  ],
  "external_routing_enabled": true,
  "scheduler": {
    "in_flight_total": 1,
    "max_concurrent": 2,
    "queue_depth": 0
  },
  "federation_enabled": true
}
```

Notes:
- `endpoint` is exposed for visibility/debugging only — **pearl must not
  use it to bypass the proxy**. The name is what pearl sets on the actual
  request; the proxy re-resolves it independently.
- `scheduler` is proxy-wide, not per-model (today's scheduler has one
  shared GPU concurrency gate across all models). If `in_flight_total` is
  at `max_concurrent` and `queue_depth` is climbing, that's a signal the
  whole node is saturated — pearl can choose to still send the request
  (the proxy's own `queue_timeout_ms` + federation will handle it
  gracefully) or hold back, but it shouldn't try to compute per-model
  availability from this alone.

### 2. Forwarding a routed request

Pearl POSTs to the proxy exactly like any client would (`/v1/messages` or
whatever path your agents already use), with two additional top-level
fields:

```json
{
  "model": "glm-reasoning",
  "_memory_preaugmented": true,
  "messages": [
    {"role": "system", "content": "...memory context pearl retrieved..."},
    {"role": "user", "content": "..."}
  ]
}
```

| Field | Type | Meaning |
|---|---|---|
| `model` | string | Must match a name in `model_registry` (from `/routing/targets`). If it doesn't match anything registered, the proxy silently falls back to its default `vllm_host`/`vllm_port` (or vLLM Router) — same as a direct client call naming an unregistered model. This is intentional: unknown names never hard-fail. |
| `_memory_preaugmented` | boolean | Set `true` when pearl already injected memory context. The proxy strips this field before forwarding to vLLM either way — vLLM never sees it. |

Both fields are read from **request bodies going through the normal
per-project session/preprocessing path** — i.e. wherever the request ends
up (local vLLM, vLLM Router, or federated to a peer DGX), routing
resolution and the pre-augmented flag are honored consistently.

### 3. Manual escape hatch — `_route_endpoint`

Rarely needed under Design B, but still available: if a request sets
`_route_endpoint` to a raw URL, the proxy forwards there directly,
bypassing `model_registry` lookup entirely. This takes priority over
`model`-based resolution if both are present. Intended for one-off
debugging, not for pearl's normal traffic.

## Stateless mode — for classification calls, not just generation

Pearl's classifier calls `vllm_proxy` too (see `pearl_classifier`'s design
note on why the classifier is just another registered model rather than
a separate LLM stack). Routing those calls through the *normal* request
pipeline turned out to be a real bug, not just an efficiency concern:

`vllm_preprocess:project_key/1` derives a session key by looking for a
working-directory label or a `/home/<user>/<project>` path in the
system+first-user text. A synthetic classifier prompt ("You are a routing
classifier...") contains neither, so classify calls for *every* project
collapsed onto the same fallback project_key — meaning every concurrent
agent's classification traffic funneled through **one shared
`vllm_session` gen_statem process**, serializing what should be
independent, parallel classify calls, and latching a stale task-anchor
from the first-ever classify call into every subsequent one forever.

**Fix**: any request that sets `"_stateless": true` bypasses `vllm_session`
entirely — no project_key derivation, no TrajRAG lookup, no task-anchor
injection, no proactive compaction. It still resolves `"model"` via
`model_registry` and still goes through admission control — just a
**separate, smaller, dedicated pool** (`vllm_stateless_scheduler`, config:
`stateless_max_concurrent` / `stateless_queue_timeout_ms`) rather than the
main `vllm_scheduler`. This matters in both directions: a burst of
classify calls can't cannibalize slots real generation needs, and a
long-running generation request can't make a classify call wait behind it.

```json
{
  "model": "pearl-classifier",
  "_stateless": true,
  "messages": [...]
}
```

Use `"_stateless": true` for any short-lived, single-shot call that
doesn't belong to a real multi-turn agent conversation — classification
is the motivating case, but the same applies to any other lightweight
proxy-internal LLM call you might add later. Don't use it for actual
agent conversation turns — those need the real session/TrajRAG pipeline,
which is exactly what `"_stateless"` skips.

## Configuration (proxy side)

```erlang
%% config/sys.config

{model_registry, #{
    <<"qwen3-coder-next">> => #{endpoint => <<"http://127.0.0.1:8001">>},
    <<"glm-reasoning">>    => #{endpoint => <<"http://10.0.0.5:8002">>}
}},

{external_routing_enabled, true},   %% turn on once pearl is deployed

{external_preaugmented_field, <<"_memory_preaugmented">>},  %% default, rarely changed
{external_routing_field,      <<"_route_endpoint">>}         %% manual escape hatch field name
```

With `external_routing_enabled = false` (the default), both fields are
no-ops — the proxy behaves exactly as if pearl didn't exist, so it's safe
to ship this ahead of pearl actually being deployed.

## What stays entirely inside vllm_proxy, unaffected by pearl

- **TrajRAG.** Task-continuity anchor injection and trajectory-memory
  lookup (`vllm_session`, `vllm_memory`, `vllm_trajrag`) run exactly as
  before. The only change is: if a request arrives pre-augmented, the
  proxy skips its *own* TrajRAG query for that session's first message
  (avoiding double-injection) — everything else (anchor re-injection every
  turn, compaction, session isolation per project) is untouched.
- **Scheduler, compaction, retry-on-overflow.** None of this cares who
  routed the request or what memory it carries.
- **Federation.** A pearl-routed request that lands on a saturated local
  node still gets forwarded to a peer DGX exactly as any other request
  would, including the federation reserve percentage.
- **Resource quotas.** Per-project/team limits apply identically whether
  a request came directly from an agent or via pearl.

## Monitoring

- `GET /routing/targets` — confirm the registry and enabled-state look
  right after a config change.
- Proxy logs at `notice` level show every resolution decision:
  `vllm_request: resolved model=... -> ... via model_registry`
- `vllm_session: skipping TrajRAG lookup for ... — request pre-augmented
  by external router` confirms the pre-augmented flag is being honored.
- Existing `/metrics`, `/metrics/prometheus`, and `/dashboard` are
  unaffected — request counts, latency, and compaction stats are tracked
  the same way regardless of routing source.

## What pearl must NOT do

- Must not pick a concrete `host:port` for the normal case — only a
  registry name. (The `_route_endpoint` escape hatch exists but is not
  the intended primary path.)
- Must not attempt its own GPU admission control, retries on 503, or
  federation logic — the proxy already does all of this; duplicating it
  in pearl risks the two systems fighting over the same capacity.
- Must not assume `/routing/targets`' `scheduler` block is per-model —
  it's proxy-wide.
