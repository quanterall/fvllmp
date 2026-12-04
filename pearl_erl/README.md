# erlang-pearl (pearl_erl)

Semantic router sitting between agents and `vllm_proxy`. Classifies each
request (memory type + model) using its own small LLM, retrieves relevant
context from `hybrid_memory_proxy`, and forwards the augmented request to
`vllm_proxy` — which owns all topology, admission control, quotas, and
federation. See `vllm_proxy`'s `docs/EXTERNAL_ROUTING_DESIGN_B.md` for the
full contract this project implements the pearl side of.

## v0.2 — Four fixes from a fresh code review

A review of all 11 original modules (not relying on memory of what was
built across a long design conversation, but actually re-reading the
source) found four real issues, all fixed and behaviorally verified —
not just compiled — before shipping:

1. **`project_key` derivation now genuinely matches `vllm_proxy`'s own.**
   The original `derive_project_key/1` in `pearl_http.erl` looked for a
   `role="system"` message inside `"messages"` — but Anthropic's actual
   Messages API convention (what `vllm_proxy` expects) puts the system
   prompt in a top-level `"system"` field, not a message role. It also
   had no path-heuristic fallback, and even its final hash fallback used
   a different format than `vllm_proxy`'s real one. All three meant
   pearl-routed traffic almost never landed in the same TrajRAG session
   as the same project hitting `vllm_proxy` directly. Replaced with
   `pearl_project_key.erl`, a byte-for-byte port of
   `vllm_preprocess:project_key/1` — kept in its own module specifically
   so it's easy to diff against that source of truth if it's ever
   changed there.

2. **Circuit breakers for auxiliary calls** (`pearl_circuit_breaker.erl`)
   — classification (→ `vllm_proxy`) and memory augmentation (→
   `hybrid_memory_proxy`) each get their own breaker, opening only after
   several *consecutive* failures (not the first one — the exact bug
   already found and fixed once in `vllm_proxy`'s own LightRAG
   integration; this implementation was explicitly tested against that
   same property before being wired in). Deliberately never applied to
   the real generation forward — an auxiliary enrichment step being
   known-down is a reason to skip it fast, not a reason to fail the
   whole request.

3. **`extract_text/1` no longer injects raw Erlang term dumps into the
   LLM's context.** If a memory backend's response didn't match any
   expected key, the old fallback serialized the *entire* response map
   with `io_lib:format("~p", ...)` and handed that to the model as
   "memory content" — Erlang-term-syntax garbage could end up in a real
   prompt. Now logs a warning and returns no augmentation instead.

4. **Classifier model-name hallucination check.** The classifier prompt
   says "choose ONLY from this list," but nothing previously verified
   the returned model actually was in that list. Now validated, with a
   `classifier_hallucinated_model` stat counter so you have visibility
   into how often it happens (worth tuning the prompt/model if this
   climbs) — with guards against false positives when the target list is
   empty (startup race) or the classifier simply returned the configured
   default.

## Architecture (4 components)

```
Agent (Claude Code, Hermes, ...)
   │  POST /route
   ▼
pearl_erl  (this project)
   ├─ pearl_classifier   → ONE call to vllm_proxy (model="pearl-classifier")
   │                       decides: read backend, model, persist?, write backend
   ├─ pearl_memory_client → read: calls hybrid_memory_proxy for context
   ├─ pearl_targets       → polls vllm_proxy GET /routing/targets (cached)
   ├─ pearl_vllm_client   → forwards augmented request, model=<chosen>
   │                        "_memory_preaugmented": true
   └─ pearl_memory_client → write: fire-and-forget persist_async/4,
                             AFTER the response is already on its way back
                             (only if classifier said persist=true)
   ▼
vllm_proxy   — resolves model name → endpoint, scheduler, TrajRAG session
   memory (unrelated to whatever pearl fetched/wrote), compaction, federation
   ▼
hybrid_memory_proxy — fans out to mem0 / graphiti / letta / lightrag / codebase / task_memory
```

## Why the classifier isn't a separate LLM stack

pearl's "internal small LLM" is just another entry in vllm_proxy's
`model_registry` — a small, fast model dedicated to classification. Pearl
calls it exactly the way it calls any other model. This keeps vllm_proxy's
scheduler as the single admission-control chokepoint for **all** GPU
usage, including pearl's own classification calls — no ungoverned
side-channel consumer of GPU time that the proxy's quotas/scheduler can't
see.

## Prerequisites

1. **vllm_proxy** running with:
   - `{external_routing_enabled, true}`
   - `model_registry` containing at least:
     - a classifier model name matching `classifier_model` in this
       project's `sys.config` (default `<<"pearl-classifier">>`)
     - your real model(s), e.g. `<<"qwen3-coder-next">>`
   - `GET /routing/targets` reachable (it's a built-in route, nothing to
     configure beyond the above)

2. **hybrid_memory_proxy** running with the `hybrid_memory_proxy_http.erl`
   fix applied (the version shipped before this had non-functional HTTP
   endpoints — see that project's own notes). Its `/memory/search`,
   `/memory/letta/search`, `/memory/lightrag/query`, `/memory/search` with
   `"backend": "codebase"`, `/hybrid/search`
   endpoints must actually work for `pearl_memory_client` to get real
   context back.

## Configuration

`config/sys.config`:

```erlang
{pearl_erl, [
    {http_port, 8500},
    {vllm_proxy_url, "http://127.0.0.1:8002"},
    {vllm_proxy_chat_path, "/v1/messages"},
    {classifier_model, <<"pearl-classifier">>},
    {default_model, <<"qwen3-coder-next">>},
    {hybrid_memory_proxy_url, "http://127.0.0.1:9000"}
]}
```

## Running

```bash
rebar3 get-deps
rebar3 compile
rebar3 shell   # or build a release: rebar3 as prod release
```

## task_memory — cross-session, cross-project "how was this solved before"

The sixth backend, and the one that actually closes the loop this whole
project exists for: a durable record of **how past tasks were solved**,
shared across every session and every project — not per-session (that's
`vllm_proxy`'s TrajRAG, which forgets when a session ends) and not
per-user-fact (that's `mem0`).

Implementation lives in `hybrid_memory_proxy`'s `task_memory_store.erl` —
a dets-backed store (durable across restarts) with an in-memory ets
mirror for fast search. Scoring prefers cosine similarity over
embeddings computed via `vllm_proxy`'s own model_registry-resolved
embedding model (same `"_stateless"` mechanism `pearl_classifier` uses —
no separate embedding service, no ungoverned GPU consumer outside
`vllm_proxy`'s scheduler), falling back to keyword/token-overlap scoring
per-record when embeddings are disabled or unavailable for that specific
record or query. See `hybrid_memory_proxy`'s
`docs/ENABLING_TASK_MEMORY_EMBEDDINGS.md` for the one-time setup.

**Search is cross-project by default** — a procedure solved in project A
is findable from project B. That's deliberate, not an oversight: the
entire point of this backend is stopping the same class of problem from
being re-solved from scratch in a different project.

Reached through the same `/memory/add` / `/memory/search` HTTP contract
as every other backend, with `"backend": "task_memory"` — no separate
routes. `pearl_classifier` is instructed to prefer `task_memory` whenever
a request looks like "implement/fix/refactor/debug X" rather than a
fact lookup, for both the read side (step 1) and the write side (step 4).

## Write-back — closing the memory loop

After `vllm_proxy` returns a response, pearl can write that turn back to
memory so a similar question next time gets answered from memory instead
of re-asking the model. This is decided in the **same** classifier call
that picks the read backend — no second LLM round-trip:

```json
{
  "memory_backend": "mem0",
  "model": "qwen3-coder-next",
  "persist": true,
  "write_backend": "mem0"
}
```

- `persist` — whether this turn is worth remembering (facts, decisions,
  preferences) vs. transient/one-off (most questions).
- `write_backend` — `mem0 | graphiti | letta | none`. Independent of
  `memory_backend` — you can read codebase context but write the outcome
  to `mem0`, for instance. **Never `lightrag` or `codebase`** — both are
  read-only in `hybrid_memory_proxy`; `pearl_classifier` downgrades either
  to `none` defensively if the model picks them anyway, and
  `pearl_memory_client:do_persist/4` rejects them a second time
  independently of that.

The actual write (`pearl_memory_client:persist_async/4`) is fire-and-forget,
spawned after the response is already on its way back to the agent — a
slow or failed write never adds latency or fails the agent's request. No
persistence happens if the forward to `vllm_proxy` itself failed (nothing
worth remembering from half a turn with no real answer).

## HTTP API

| Endpoint | Method | Purpose |
|---|---|---|
| `/route` | POST | Main entry point — agents send requests here instead of `vllm_proxy` directly |
| `/health` | GET | Liveness, includes whether the `/routing/targets` cache is stale |
| `/stats` | GET | Request counters (per memory-backend classification, ok/error forwards) |
| `/admin/reload` | POST | Reload config + force an immediate `/routing/targets` refresh |

### Example request to `/route`

Same shape you'd send to `vllm_proxy` directly, minus `"model"` — pearl
decides that:

```json
{
  "messages": [
    {"role": "system", "content": "...CLAUDE.md content..."},
    {"role": "user", "content": "Can you find where we store the retry logic and add a max-attempts cap?"}
  ]
}
```

Pearl will:
1. Derive a `project_key` from the system prompt (same hashing approach
   `vllm_proxy` itself uses, so the same project lands in the same
   TrajRAG session whether it goes through pearl or hits `vllm_proxy`
   directly).
2. Classify the user message via the `pearl-classifier` model.
3. Fetch relevant context from whichever memory backend was chosen.
4. Forward to `vllm_proxy` with `"model"` set and the context injected.

## Known v0.1 Limitations

- **`task_memory` uses semantic search when enabled, keyword-overlap
  otherwise.** `task_memory_store` (on the `hybrid_memory_proxy` side)
  calls `vllm_proxy`'s own model_registry-resolved embedding model for
  cosine-similarity scoring — same `"_stateless"` mechanism as
  `pearl_classifier`'s calls, no separate embedding service. This needs
  a small amount of one-time setup (an embedding model registered in
  `vllm_proxy`'s `model_registry` + `embeddings_enabled: true` on the
  `hybrid_memory_proxy` side) — see
  `hybrid_memory_proxy`'s `docs/ENABLING_TASK_MEMORY_EMBEDDINGS.md`.
  Falls back to keyword-overlap scoring per-record automatically if
  embeddings are disabled, the embedding call fails, or a record was
  written before embeddings were turned on — nothing breaks either way.
- **No SSE streaming passthrough.** `pearl_http_client` is synchronous,
  non-streaming `httpc`. If your agents expect streamed completions, this
  needs `gun`-based streaming (mirroring `vllm_proxy`'s own
  `vllm_upstream.erl`) before production use.
- **Graphiti has no dedicated search path** in `hybrid_memory_proxy` yet
  — classified `graphiti` requests currently fall back to the combined
  mem0 search. Fine as a placeholder; split out once
  `hybrid_memory_proxy`'s `routing_manager` grows a graphiti-only query.
- **`codebase` backend is read-only.** `hybrid_memory_proxy` reaches
  `codebase-memory-mcp` via its embedded HTTP `/rpc` endpoint (a
  read-only mirror of its stdio MCP tool interface, backed by a separate
  read-only SQLite connection) — there is no write path for this
  backend. Enforced twice: `pearl_classifier` downgrades
  `write_backend: codebase` (or `lightrag`) to `none` before it's ever
  used, and `pearl_memory_client:do_persist/4` rejects both independently
  as a second line of defense.
- **No graphiti-only write path** in `hybrid_memory_proxy` yet —
  `write_backend: graphiti` currently goes through the combined
  `default` add (dual-writes mem0+graphiti) rather than a dedicated
  graphiti-only endpoint. Same underlying gap as the read-side limitation
  below.
- **No auth between agent ↔ pearl ↔ vllm_proxy ↔ hybrid_memory_proxy.**
  All four are assumed to be on a trusted internal network for now.
- **Classifier prompt is a first draft.** `pearl_classifier:build_classifier_prompt/1`
  is intentionally simple (one system message, expects raw JSON back) —
  expect to iterate on this once you're looking at real classification
  quality against your actual model.

## What's Deliberately NOT Here

- Model/endpoint topology, GPU admission control, resource quotas, DGX
  federation — all of that is `vllm_proxy`'s job, unconditionally. Pearl
  never picks a `host:port` and never manages concurrency.
- TrajRAG session-continuity memory — stays inside `vllm_proxy`,
  independent of whatever pearl fetches from `hybrid_memory_proxy`.
