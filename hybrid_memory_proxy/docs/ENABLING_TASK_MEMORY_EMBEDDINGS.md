# Enabling Semantic Search for task_memory (Qwen3-Embedding-0.6B)

`task_memory_store` can score matches two ways: keyword/token-overlap
(always available, zero setup) or cosine similarity over real embeddings
(better recall, requires the setup below). This doc uses
**Qwen3-Embedding-0.6B** — chosen over bge-m3 for this deployment since it
shares the Qwen3 family already running as the main coding model, and its
vLLM serving path has fewer quirks (no `--trust-remote-code`, no
Matryoshka-dimension rejection).

## Why this goes through `vllm_proxy`, not a separate embedding service

Same principle as `erlang-pearl`'s classifier: GPU serving stays unified
under `vllm_proxy`'s own scheduler and admission control, rather than
introducing a second, ungoverned GPU consumer it can't see or govern. An
embedding model is just another entry in `vllm_proxy`'s `model_registry`.
`vllm_embedder.erl` calls it exactly the way `pearl_classifier` calls
`pearl-classifier` — same `"_stateless": true` mechanism, same dedicated
`vllm_stateless_scheduler` pool, same graceful degradation if it's
unreachable.

**No changes were needed inside `vllm_proxy` itself** to support this —
`vllm_request:execute/4` already tolerates a request with no
`"messages"`/`"max_tokens"` fields, and `vllm_upstream` forwards whatever
path the caller used. A `POST /v1/embeddings` with `"_stateless": true`
flows through the exact same stateless path already built for
classification calls; it just happens to hit a different upstream route.

## A real behavioral difference from bge-m3: query vs document asymmetry

Qwen3-Embedding is instruction-tuned: it retrieves noticeably better when
the **query** is prefixed with a one-sentence task instruction
(`"Instruct: ...\nQuery: {text}"`), but the **stored** text should be
embedded plain, with no prefix. This is opposite of a symmetric model
like bge-m3, where both sides are embedded identically.

`vllm_embedder.erl` handles this with two functions:
- `embed/1` — for stored records (`task_memory_store:add/3`), no prefix
- `embed_query/1` — for searches (`task_memory_store:search/2`),
  prepends `embedding_query_instruction` if configured

If you ever swap back to a symmetric model, just unset
`embedding_query_instruction` — both functions become identical again,
no call-site changes needed anywhere.

## Setup

### 1. Download the model

```bash
huggingface-cli download Qwen/Qwen3-Embedding-0.6B --local-dir /home/fvllmp/models/Qwen3-Embedding-0.6B
```

### 2. Serve it (separate vLLM instance, separate port)

**Free up GPU headroom first.** If your main coding model is already
running with `--gpu-memory-utilization 0.95`, there's no room for a
second process — lower it (e.g. to `0.80`) before starting the embedder.

```bash
vllm serve /home/fvllmp/models/Qwen3-Embedding-0.6B \
  --task embed \
  --served-model-name task-memory-embedder \
  --port 8004 \
  --host 0.0.0.0 \
  --gpu-memory-utilization 0.12 \
  --max-model-len 4096 \
  --dtype bfloat16
```

Notes:
- `--served-model-name task-memory-embedder` is **not optional** — must
  match exactly what you register in `vllm_proxy`'s `model_registry` and
  `hybrid_memory_proxy`'s `embedding_model` config below. `vllm_proxy`
  forwards the request's `"model"` field unchanged; a mismatch means this
  vLLM instance rejects the request outright.
- Unlike bge-m3, **no `--trust-remote-code` needed** — Qwen3-Embedding is
  a native Qwen3 decoder architecture, not a custom wrapper class.
- If your installed vLLM version doesn't recognize `--task embed`, check
  `vllm serve --help` — some recent versions use `--runner pooling`
  instead. Flag naming has shifted across vLLM releases; confirm against
  what you actually have installed before assuming either is current.
- Qwen3-Embedding supports Matryoshka dimension truncation (unlike
  bge-m3), so passing a `"dimensions"` field in requests is valid here if
  you ever want a smaller vector — not required, and this guide doesn't
  use it.

### 3. Register in `vllm_proxy`

Edit `config/sys.config`:

```erlang
{model_registry, #{
    <<"qwen3-coder-next">>     => #{endpoint => <<"http://127.0.0.1:8001">>},
    <<"task-memory-embedder">> => #{endpoint => <<"http://127.0.0.1:8004">>}
}},
{external_routing_enabled, true},
```

Reload without restarting:

```bash
curl -X POST http://localhost:8002/admin/reload
```

### 4. Enable in `hybrid_memory_proxy`

Edit its `config/sys.config`:

```erlang
{embeddings_enabled, true},
{vllm_proxy_url, "http://127.0.0.1:8002"},
{embedding_model, <<"task-memory-embedder">>},
{embedding_timeout_ms, 5000},

%% Qwen3-Embedding-specific: prefix queries (not stored documents) with
%% a task instruction — see vllm_embedder.erl's module doc. Unset this
%% (or remove the line) if you switch to a symmetric model like bge-m3.
{embedding_query_instruction,
 <<"Instruct: Given a description of a task, retrieve past procedures "
   "that solved a similar task\nQuery: ">>}
```

Restart `hybrid_memory_proxy` for the config to take effect.

### 5. Test, in order

**5a. The embedder directly, bypassing everything:**
```bash
curl -s http://localhost:8004/v1/embeddings \
  -H 'content-type: application/json' \
  -d '{"model":"task-memory-embedder","input":"test"}' | head -c 300
```
Confirms the model actually loaded and serves. Expect
`{"data":[{"embedding":[... floats ...]`. Note the vector length — you'll
want it consistent across every record ever stored.

**5b. Through `vllm_proxy`'s stateless path:**
```bash
curl -s http://localhost:8002/v1/embeddings \
  -H 'content-type: application/json' \
  -d '{"model":"task-memory-embedder","input":"test","_stateless":true}' | head -c 300
```
Same output as 5a confirms routing resolution works. Check `vllm_proxy`
logs for `resolved model=task-memory-embedder -> http://127.0.0.1:8004
via model_registry`.

**5c. Confirm the query-instruction asymmetry is actually applying** —
embed the same text once as a "document" and once as a "query" and
confirm the vectors differ (they should, since the query version has the
instruction prepended):
```bash
# Document-side (no instruction) — what add/3 sends
curl -s http://localhost:8002/v1/embeddings \
  -H 'content-type: application/json' \
  -d '{"model":"task-memory-embedder","input":"fix the retry logic","_stateless":true}' \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['data'][0]['embedding'][:5])"

# Query-side (WITH instruction) — what search/2 actually sends via embed_query/1
curl -s http://localhost:8002/v1/embeddings \
  -H 'content-type: application/json' \
  -d '{"model":"task-memory-embedder","input":"Instruct: Given a description of a task, retrieve past procedures that solved a similar task\nQuery: fix the retry logic","_stateless":true}' \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['data'][0]['embedding'][:5])"
```
The first few floats should differ between the two — if they're
identical, the instruction isn't taking effect (check for a typo in the
config binary, or that the model actually attends to the prefix as
intended rather than truncating it).

**5d. The real test — semantic recall on a paraphrase, not a keyword
match:**
```bash
# Store a procedure
curl -s -X POST http://localhost:9000/memory/add \
  -H 'content-type: application/json' \
  -d '{"user_id":"test-project","content":[
        {"role":"user","content":"How do I fix the jiffy byte_size crash on JSON encode?"},
        {"role":"assistant","content":"jiffy:encode/1 can return iodata instead of a flat binary. Wrap the result in iolist_to_binary/1 before calling byte_size/1."}
      ],"backend":"task_memory"}'

# Search with DIFFERENT words for the same problem
curl -s -X POST http://localhost:9000/memory/search \
  -H 'content-type: application/json' \
  -d '{"user_id":"test-project","query":"byte_size fails on encoded output from the JSON library","backend":"task_memory"}'
```
If this returns the stored record with a meaningfully high score despite
almost no shared words, embeddings are working end to end. If the score
is low/zero, check `hybrid_memory_proxy`'s logs for `task_memory_store:
query embedding failed` or `embedding failed for new record`.

**5e. Confirm it persisted correctly:**
```bash
curl -s http://localhost:9000/health | python3 -m json.tool
```
`task_memory_records` should show `1` (or however many you've added).

## What happens to records written before this was enabled

Nothing breaks. Every record has an `embedding` field that's `undefined`
if it was written before embeddings were enabled, or if the embedding
call happened to fail at write time. Search scores each record
individually: cosine similarity when both the query and that specific
record have an embedding, keyword-overlap fallback otherwise. Old records
just keep scoring via keyword overlap until they're re-added — nothing
needs a bulk migration for this to work correctly.

**One thing that DOES need a migration**: if you ever switch to a
different embedding model with a different vector dimension, existing
stored embeddings become incompatible (cosine similarity between
different-length vectors returns 0.0 rather than crashing — see
`cosine_similarity/2`'s dimension-mismatch clause — so old records
silently fall back to keyword scoring rather than erroring, but they
won't benefit from semantic search until re-added under the new model).

## Known limitation: write-path blocking

`task_memory_store` is a single `gen_server`. `add/3` blocks on the
embedding HTTP call (bounded by `embedding_timeout_ms`) before returning
— while blocked, concurrent `search/2` or `add/3` calls queue up behind
it. This is fine for how it's currently used (writes only come from
`pearl`'s fire-and-forget `persist_async/4`, already off the agent's
critical path), but if write volume ever gets high enough for this to
become a bottleneck, the fix is offloading embedding computation to a
worker pool before the `gen_server:call` rather than doing it inside the
call — not done here to keep this implementation focused, flagged so
it's a known, deliberate tradeoff rather than a surprise.

