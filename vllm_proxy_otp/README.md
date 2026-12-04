# vllm_proxy (OTP)

An Erlang/OTP rewrite of the Python vLLM proxy, designed for **multiple
concurrent Claude Code agents** on the DGX Spark. Adds per-project memory
via TrajRAG (trajectory-aware memory), supervised process isolation per
project, and a "task continuity anchor" to stop agents from losing track
of what they were asked to do.

## Architecture

```
vllm_proxy_sup (one_for_one)
├── vllm_config            — app-env config wrapper
├── vllm_stats              — ETS counters, /stats endpoint
├── vllm_session_registry   — ETS: project_key -> session Pid
└── vllm_session_sup (simple_one_for_one)
    └── vllm_session × N    — one gen_statem per project

vllm_proxy_app
└── cowboy listener (port 8002)
    └── vllm_handler         — routes: /health /stats /* (proxy)
        ├── vllm_session_sup:get_or_start/1
        ├── vllm_session:preprocess/2
        ├── vllm_request:execute/4   — cap + retry + reactive compaction
        │   ├── vllm_upstream         — gun client to vLLM (or vLLM Router)
        │   └── vllm_compactor        — summarise via vLLM, persist via vllm_memory
        └── vllm_preprocess           — pure functions (strip/truncate/estimate)

vllm_memory   — backend-agnostic memory facade (currently: TrajRAG only)
vllm_trajrag  — best-effort HTTP client to local TrajRAG server
```

### Per-project isolation

Each Claude Code agent sends its full CLAUDE.md content as part of the
system prompt on every request. `vllm_preprocess:project_key/1` hashes the
first 4000 bytes of the system prompt (SHA-256, truncated) to derive a
stable `project_key`. Each project gets its own `vllm_session` gen_statem,
so multiple agents working on different projects don't share or corrupt
each other's task-anchor / memory state — but agents working on the *same*
project (e.g. two terminals in the same repo) share one session and one
memory namespace.

### Task continuity anchor

On the first request seen by a session, `vllm_session` extracts the first
user message as the "task anchor" and:

1. Queries the memory backend (TrajRAG by default, via `vllm_memory`) for
   the prior trajectory related to that project.
2. Injects both the anchor and any recalled memory as extra `system`
   blocks: `## TASK CONTINUITY ANCHOR` and `## PROJECT MEMORY`.

**Every subsequent request** re-injects the anchor block, regardless of
context drift or compaction — so the model always has a constant reminder
of what it was asked to do and an explicit instruction to keep working
autonomously instead of asking the user.

### Context management pipeline (per request)

1. **Strip thinking** — `<think>...</think>` / `{"type":"thinking"}` blocks
   are removed from all assistant messages *except* the last `keep_recent`
   (default 8) — preserving the model's active working memory while
   reclaiming tokens spent on old reasoning.
2. **Truncate tool results** — any `tool_result` content over
   `tool_result_max` chars (default 8000) is capped with a
   `...[truncated by proxy]` marker.
3. **Inject anchor + memory** (first request only for memory; anchor every
   request).
4. **Proactive compaction** — if the estimated token count exceeds
   `proactive_threshold` (default 100000), summarise everything except the
   last `keep_recent` messages via a vLLM call, persist the summary via
   the memory backend (TrajRAG by default), and replace the old messages
   with `[compaction marker, summary] ++ recent`.
5. **Cap max_tokens** to `max_tokens_cap` (default 4096) — done in
   `vllm_request`, not `vllm_session`.
6. **Send to vLLM.** On context-overflow error (parsed from vLLM's
   "maximum context length is X ... value=Y" message):
   - if input tokens > `compact_threshold` (default 110000) and not yet
     compacted this request → **reactive compaction**, retry;
   - otherwise → shrink `max_tokens` to `model_max - input - safety_buffer`
     and retry.
   - Up to `max_attempts` (default 4) total, each using vLLM's
     freshly-reported token count (handles vLLM's "at least X"
     under-reporting — it converges in 1-2 retries).

## Multi-agent architecture

This proxy is designed to sit in front of **multiple concurrent Claude
Code agents** sharing one vLLM instance. Here's how isolation and
contention are handled at each layer:

**Per-project session isolation.** Every request is routed by
`project_key` (derived from the working directory — see `vllm_preprocess:
project_key/1`) to its own `vllm_session` gen_statem, spawned on demand
by `vllm_session_sup` (a `simple_one_for_one` supervisor). Two agents
working on two different projects get two completely independent
sessions: separate task anchors, separate idle timers, separate
memory-backend state (project-namespaced within TrajRAG). Two agents
working on the *same* project (unusual, but possible) would share a
session — this is intentional, not
a bug, since they're working on the same task continuity.

**The real shared bottleneck is the GPU, not the proxy.** All sessions
proxy through to the *same* vLLM process, which has one GPU's worth of
KV-cache and compute. The proxy doesn't (and can't) parallelize actual
generation beyond what vLLM itself schedules — `Running: N reqs, Waiting:
M reqs` in vLLM's own logs is the ground truth for how many requests are
genuinely executing concurrently versus queued. The proxy's job is to
make sure each individual request that reaches vLLM is well-formed
(capped, truncated, compacted) — not to add its own scheduling on top of
vLLM's.

**Compaction concurrency is explicitly controlled.** This is the one
place the proxy itself does cross-agent coordination:
`vllm_compaction_limiter` caps how many summarization calls (the proxy's
own extra, invisible-to-the-user vLLM calls) can run at once across
*all* sessions combined, regardless of how many agents are active. This
prevents a thundering herd — e.g. three long sessions all crossing
`proactive_threshold` within the same few seconds — from competing with
real generation requests and with each other. Real generation requests
are never throttled by this; only the proxy's own background
summarization work is.

**What to watch with multiple agents active:**
- `GET /sessions` — confirm each agent has its own `project_key` and a
  sane `task_anchor`; if two unrelated agents show the same
  `project_key`, something is misidentifying the project (check the
  `project_key via ...` log line for which strategy matched).
- vLLM's own engine log line (`Running: N reqs, Waiting: M reqs, GPU KV
  cache usage: X%`) — this is the actual contention signal. If `Waiting`
  is consistently > 0, agents are queueing on the GPU itself; no proxy
  setting fixes that, only more GPU capacity or fewer concurrent agents.
- `/stats`' `last_estimated_tokens` vs `last_real_output_tokens` per
  session isn't separable in the current global `/stats` (it's
  proxy-wide, not per-session) — `/sessions`' per-session view is the
  right place to look for an individual agent's state.

## Resource scheduling

`vllm_scheduler` gives explicit control over how GPU capacity is shared
across concurrent agents/projects, instead of leaving everything to FIFO
contention at the vLLM level.

**How it works:** every request acquires a slot from `vllm_scheduler`
before it's sent to vLLM, and holds it for the request's entire lifetime
(including streaming). Two limits apply simultaneously:

- `max_vllm_concurrent` (global) — total requests in flight to vLLM at
  once, across every project combined.
- `max_concurrent` (per-project, from the project's resource profile) —
  how many of those global slots a single project can hold at once.

When the limit is reached, new requests queue **inside the scheduler**
(not inside vLLM, which has no priority concept) and are granted slots in
**priority order** as they free up — highest `priority` first, FIFO
within the same priority.

**Configure per-project priority in `sys.config`:**

```erlang
{max_vllm_concurrent, 2},

{resource_profiles, #{
    <<"default">>     => #{priority => 5,  max_concurrent => 1},
    <<"my-project">> => #{priority => 10, max_concurrent => 2},
    <<"agents-gee">>  => #{priority => 3,  max_concurrent => 1}
}}
```

Profile keys are the **project directory name** (last segment of the
working directory path — e.g. `my-project` from
`/home/someone/my-project`), extracted automatically from Claude Code's
`<env>` block via `vllm_preprocess:project_name/1`. No agent-side
configuration needed. Unlisted projects fall back to the `default`
profile.

Profiles can also override `max_tokens_cap` per project — useful for
giving a high-priority project a larger output budget while keeping
others tighter.

**Observe it:**

```bash
curl -s http://localhost:8002/scheduler | python3 -m json.tool
```

Shows `in_flight_total`, `queue_depth`, per-project slot counts, and the
full priority-ordered queue with wait times. Also visible live on
`/dashboard`.

## Federation (multi-DGX resource sharing)

If you run multiple DGX systems (or any machines each running their own
proxy + vLLM), `vllm_federation` lets a busy proxy transparently forward
requests to an idle peer's vLLM instead of queuing locally.

**How it works:**

```
DGX-A (busy)                                  DGX-B (idle)
Claude Code → proxy-A
                  ↓ preprocess (session, compaction, truncation — ALWAYS
                  ↓             happens on the ORIGINATING proxy)
             scheduler-A  ← at capacity (max_vllm_concurrent reached)
                  ↓ best_available_peer() finds DGX-B has room
             vllm_federation ─────────────────→ proxy-B :8002
                  ↑ SSE stream relayed back               ↓ scheduler-B
Claude Code ←──────────────────────────────     vLLM-B (local)
```

Key properties:

- **Preprocessing always happens locally.** The originating proxy owns
  the session (task anchor, compaction state) — only the
  already-preprocessed inference request is sent to the peer. The peer
  does NOT re-run preprocessing (it would double-strip thinking blocks,
  double-truncate tools, etc) — it detects the `X-Proxy-Auth` +
  `X-Proxy-Preprocessed` headers and routes straight to its own
  scheduler → local vLLM.
- **The peer's scheduler still applies.** DGX-B can't be overloaded by
  blind forwarding — federated requests go through `scheduler-B` exactly
  like a local request would, respecting DGX-B's own
  `max_vllm_concurrent`/per-project limits.
- **Federation only triggers when needed.** With
  `federation_prefer_local=true` (default), a peer is only consulted once
  the LOCAL scheduler is already full — an idle local GPU is always
  preferred over network latency to a peer.
- **Automatic fallback.** If the chosen peer turns out to be unreachable
  (stale capacity cache, network blip), the request falls back to running
  locally rather than failing outright.
- **No vLLM port exposure.** Federation is proxy-to-proxy (port 8002)
  only — port 8001 (vLLM itself) never needs to be reachable from the
  other host.

**Configure (on EACH DGX, pointing at the others):**

```erlang
{federation_enabled,      true},
{federation_own_token,    <<"GENERATE-WITH-openssl-rand-hex-32">>},
{federation_prefer_local, true},

{federation_peers, [
    #{name  => <<"dgx-b">>,
      url   => <<"http://10.0.0.2:8002">>,   %% or https:// behind nginx/TLS
      token => <<"THE-TOKEN-DGX-B-EXPECTS-FROM-US">>}
]}
```

Generate a strong token per direction: `openssl rand -hex 32`.
`federation_own_token` is what THIS proxy checks on **incoming** peer
requests; each peer entry's `token` is what THIS proxy **sends** when
forwarding to that peer. For two-way federation between DGX-A and DGX-B,
DGX-A's `federation_own_token` must equal the `token` DGX-B uses in its
`dgx-a` peer entry, and vice versa.

**Network setup:** for two DGX systems on the public internet, put each
proxy behind nginx with TLS and use `https://` peer URLs — never expose
port 8002 directly to the internet without TLS, since federated requests
carry full conversation content. For a private link (e.g. a WireGuard
tunnel between the two hosts), `http://` over the tunnel's private IP is
simpler and equally secure.

**Observe it:** `GET /scheduler` includes a `peers` array (status,
in-flight, queue depth, last health check) when federation is enabled —
also shown on `/dashboard` under "Federation Peers". `/stats` adds
`federated_requests` (sent to a peer), `federated_requests_received`
(accepted from a peer), and `federation_fallback_to_local` (peer attempt
failed, ran locally instead).

## Recent improvements

- **New: `vllm_federation`** — shares vLLM inference capacity across
  multiple DGX systems. When the local scheduler is at capacity and a
  peer proxy has spare GPU slots, requests are transparently forwarded
  (preprocessed locally, executed on the peer's vLLM, streamed back to
  the original client) instead of queuing. Token-authenticated
  proxy-to-proxy only — vLLM's own port is never exposed across hosts.
  Falls back to local execution if the chosen peer turns out unreachable.
  See "Federation (multi-DGX resource sharing)" above for full setup.
- **New: `vllm_scheduler`** — priority-weighted GPU concurrency control
  per project. Configure `resource_profiles` in `sys.config` to give
  important projects higher priority and/or more concurrent slots; a
  request from a high-priority project queued behind a busy low-priority
  one is granted the next free slot first. See "Resource scheduling"
  above.
- **New: the proxy now manages vLLM's own process directly**
  (`vllm_proc`), instead of requiring a separate hand-run `vllm serve`
  command or external systemd unit. With `vllm_managed=true` (default),
  the proxy spawns vLLM with every parameter read from `sys.config`
  (model path, dtype, quantization, max-model-len, GPU memory
  utilization, tool-call parser, thinking budget, port, etc) — so vLLM's
  config can never drift out of sync with what the proxy itself expects
  to talk to (its `--port` always matches `vllm_port`). Includes
  automatic restart with exponential backoff and a crash-count circuit
  breaker, graceful SIGTERM-then-SIGKILL shutdown (taking vLLM down
  cleanly whenever the proxy itself stops — no orphaned GPU process), and
  captured/rotated logs (`log/vllm.log`) with an in-memory ring buffer
  for instant tailing via `GET /vllm/log`. New control endpoints:
  `GET /vllm/status`, `POST /vllm/start`, `POST /vllm/stop`,
  `POST /vllm/restart`. Tested exhaustively against a process-lifecycle
  stand-in (spawn, health-check polling, log capture + rotation, graceful
  stop, crash detection, circuit breaker, manual recovery) — all pass.
  One real bug found and fixed during that testing: spawning via an
  external `setsid` wrapper (the original design, to ensure vLLM's own
  worker subprocesses share one signalable process group) actually
  produced an incorrect pid, because Erlang's own port-spawning machinery
  *already* isolates spawned children into a fresh session/process group
  (confirmed empirically) — wrapping an already-isolated process in
  `setsid` triggers `setsid`'s own internal fork-on-EPERM fallback,
  silently tracking the wrong (already-exited) process and making
  graceful stop hang forever waiting for an exit that could never happen.
  Fixed by spawning directly with no wrapper.
- **New: proper rotated logging for both the proxy and vLLM**, plus
  `start.sh`/`stop.sh`/`reload.sh`/`vllm-ctl.sh` operator scripts and a
  config-hot-reload endpoint. The proxy's own log now rotates via OTP's
  built-in `logger_std_h` file handler (`log/proxy.log`, 10MB × 5 files)
  alongside the existing console/journald output. `vllm_config:reload/0`
  (previously a no-op stub) now actually re-reads `config/sys.config`
  from disk and applies proxy-side values live via `POST /admin/reload` —
  no restart, no dropped sessions/stats (vLLM-launch-time settings still
  need `POST /vllm/restart` separately to take effect, since reload
  doesn't restart vLLM itself). `vllm-ctl.sh` is the consolidated
  day-to-day interface (`start`/`stop`/`restart`/`reload`/`status`/
  `vllm-start`/`vllm-stop`/`vllm-restart`/`logs`), auto-detecting whether
  the systemd unit is installed.

- **New: `truncate_old_text/3`** closes a real gap — tool_use/tool_result
  truncation bounds file writes/reads, but a long prose explanation from
  the model, or a user pasting a large log/stack-trace directly as plain
  text, was previously completely unbounded. Now caps `text`-type content
  blocks (both roles) to `old_text_max` (default 4000 chars) for any
  message OUTSIDE `keep_recent`. Recent text is preserved verbatim — the
  literal content of a just-written explanation may still matter for the
  model's immediate coherence, unlike tool content where only the outcome
  matters once known.
- **New: real usage tracking from successful responses.** `last_input_tokens`
  was previously only updated on overflow ERRORS — meaning `/stats` went
  stale the moment a session stopped failing, even though it kept growing.
  Now parses `usage.input_tokens`/`output_tokens` from non-streaming
  responses, and sniffs the same fields out of streaming SSE chunks
  (`message_start`/`message_delta` events, same chunk-overlap technique
  already used for `max_tokens_stops`) since most real Claude Code traffic
  streams. This is ground truth from vLLM, not our own estimate, so it's
  the best signal available for catching future `chars_per_token` drift
  before it causes another incident — visible continuously in `/stats`
  rather than only when something already went wrong.
- **New: `vllm_compaction_limiter` — multi-agent compaction concurrency
  control.** Each compaction is the proxy's OWN extra HTTP call to vLLM,
  invisible to the user but competing for the same single-GPU capacity as
  every agent's real generation requests. With several Claude Code agents
  running concurrently, multiple sessions could hit their compaction
  threshold within the same few seconds — without a limiter, all of them
  would fire their summarisation call simultaneously, risking the
  compaction calls THEMSELVES timing out under the resulting GPU
  contention (exactly the kind of overflow-causing failure this proxy
  exists to prevent). Caps concurrent compaction calls to
  `max_concurrent_compactions` (default 2) regardless of how many agents
  are active; real generation requests are never throttled by this, only
  the proxy's own internal summarisation calls. Fails open (doesn't block
  compaction) if the limiter process itself isn't running, and a holder
  crashing without releasing is auto-recovered via process monitor — no
  slot leaks. Tested exhaustively: cap enforcement, FIFO hand-off, clean
  timeout when saturated, crash auto-release, fail-open.
- **Fixed: a single compaction pass per request wasn't always enough,
  and the trim-buffer alone can't compensate.** Production incident: a
  request overflowed with `input_tokens=139750` against a 140000 ceiling
  — only 250 tokens of *raw* headroom before any safety buffer is even
  applied. The output had already been trimmed to 251 tokens (clearly
  several retries deep), so this was the same "off by a sliver" pattern
  seen repeatedly, but at a severity no buffer size can fix: with that
  little headroom, `max(1, ModelMax - InputTokens - AnyBuffer)` clamps to
  1 regardless of buffer size — confirmed directly in testing. The real
  problem is that the previous code only allowed ONE reactive compaction
  per request; if that single pass (using the configured `keep_recent`)
  wasn't aggressive enough, every subsequent overflow could only be
  handled by trimming output toward uselessness, never by further
  shrinking the input. Fixed two ways: (1) `safety_buffer` now escalates
  per retry attempt (`base × attempt_number`) with a hard floor
  (`final_attempt_safety_buffer`, default 4000) on the last attempt the
  loop will try, since failing there means the raw overflow error reaches
  the client unchanged; (2) up to `max_compactions_per_request` (default
  2) reactive compactions are now allowed per request — the second pass
  uses a halved `keep_recent` (`vllm_compactor:compact/5` now accepts an
  explicit override), guaranteeing genuine further size reduction rather
  than re-producing an identical, equally-oversized result.
- **Fixed: `estimate_tokens` calibration was off by 24%, based on real
  production data.** A stress test against the live proxy succeeded
  (`200 OK`), and its response usage field gave ground truth:
  `input_tokens: 100649` for a payload our own estimate (post-truncation)
  put at only 76,195 — a 24.3% undershoot, just enough to narrowly miss
  `proactive_threshold` (100000) on a real test case. Root cause: the
  assumed `chars_per_token=3.5` reflects plain English prose; tool-call/
  code-heavy content (the bulk of an agentic coding session) tokenizes
  more densely — measured at 266,682 raw bytes → 100,649 real tokens, a
  true ratio of ~2.65. Recalibrated `chars_per_token` to 2.7 and lowered
  `proactive_threshold` to 90000 for additional defense-in-depth (real
  sessions mix prose and code, so a single global ratio is inherently
  approximate). Verified: the new estimate for the same payload (98,771)
  tracks the real value (100,649) within 1.9%, correctly crossing the new
  threshold where the old defaults missed it. `vllm_session` now also
  logs the estimate on **every** request (not just when compaction
  triggers), and it's surfaced via `/stats` as `last_estimated_tokens` —
  so future drift between estimate and vLLM's real reported
  `usage.input_tokens` is visible directly in the logs without needing a
  one-off reproduction like this one.
- **Fixed: `gun_request_timeout` (30s default) far too short for large
  prompts.** This governs `gun:await/3` waiting for vLLM's *initial*
  response (status + headers) — separate from `gun_stream_timeout`, which
  only covers the ongoing SSE pump once headers have arrived. For
  several-hundred-KB prompts, vLLM needs real wall-clock time to tokenize
  and begin prefill before emitting a single byte; on this hardware that
  consistently exceeded 30s, producing `{await_error,timeout}` → `502`.
  Raised default to 300000 (matches `gun_stream_timeout`). Consider
  `--enable-chunked-prefill` on the vLLM server to reduce this further.
- **Fixed: cowboy's client-facing timeout was too short for the proxy's
  own worst-case retry path.** A single client request can internally
  involve multiple gun round-trips (up to `max_attempts` forwarding
  attempts + one compaction summary call + the final stream), each with
  its own timeout — previously cowboy's `idle_timeout`/`request_timeout`
  was set equal to `gun_stream_timeout` alone, which doesn't leave room
  for slow attempts or compaction stacked on top of the final stream. Now
  a dedicated `client_timeout` (default 900000 / 15 min) decoupled from
  the internal gun timeouts.
- **Fixed (v3): `project_key` still churned every turn even after the v2
  "Working directory" label fix.** In production, the label search never
  matched at all (3 sessions started within 7 seconds, all hitting the
  "could not find" fallback) — meaning either the env block isn't in the
  `system` field for this setup, or its exact wording differs from what
  was assumed. Rather than guess at wording again, added a
  wording-independent fallback: search the entire system prompt *and*
  first user message for the first `/home/<user>/<project>` style path
  and use that as the key — CLAUDE.md content, tool descriptions, or the
  task itself will almost always mention the project's path somewhere,
  regardless of label phrasing. (Caught and fixed a follow-on bug in this
  same change: the path regex's character class included `.`, which
  could swallow a trailing sentence-ending period — e.g. "...at
  /home/someone/my-project. It uses..." — causing the same project to hash
  differently depending on surrounding punctuation. Fixed by stripping
  trailing punctuation from each captured path segment; verified stable
  across 7 differently-punctuated mentions of the same path.)
- **Fixed (critical): proactive compaction was structurally dead.**
  `estimate_tokens` reused `flatten_content`, which caps every
  `tool_use`/`tool_result` block representation to 200 bytes — a
  deliberate choice for building small, human-readable compaction *summary*
  prompts, but wrong for *size estimation*. In an agentic coding session
  where most messages are Write/Edit/Read tool calls, the estimate only
  ever "saw" ~200 bytes per tool block regardless of real size,  so
  `proactive_threshold` (100000) essentially never fired no matter how
  large the real conversation got. Verified directly: a single 32KB Write
  call estimated at 214 bytes (160x undercount); a realistic 180-message
  session estimated at 4,677 tokens when the real count was 591,255. This
  explains why every overflow incident in this debugging arc was handled
  by the *reactive* (post-rejection) path — the proactive path had never
  once fired. Fixed with a new `raw_size/1` that computes true,
  uncapped byte size; `flatten_content` (used only for compaction summary
  prompts) is unchanged.
- **Fixed (critical): `tool_use` inputs (Write/Edit content) were
  completely unbounded.** `truncate_tool_results` only handles
  `tool_result` blocks (file *reads*, command output — content returned
  *to* the model). It never touched `tool_use` *inputs* — e.g. a Write
  call's `content` field, an entire file the model is writing. A single
  30KB Write call permanently grew every subsequent request by its full
  size and survived every compaction's `keep_recent` window untouched —
  the dominant contributor to the recurring overflow incidents in
  file-writing sessions. Fixed with `truncate_tool_use_inputs/2`, wired
  into the preprocessing pipeline right after `truncate_tool_results`,
  capping every string field in a tool_use's `input` map to
  `tool_use_input_max` (default 4000 chars). TodoWrite/TodoRead are
  exempt (same as tool_result truncation) since their input *is* the
  task-tracking state.
- **`max_attempts` raised 4→6, `safety_buffer` raised 512→768.** Even
  with both fixes above, a session can still need compact-then-trim-then-trim
  to converge, and vLLM's "at least X" error message has been observed to
  undercount the real tokenized prompt by a small margin (off-by-~1 on a
  final retry). The previous defaults occasionally ran out of attempts
  before converging and returned the overflow error to the client instead
  of resolving it.
- **Fixed: `project_key` changed every turn (session churn).** The original
  implementation hashed the first 4000 bytes of the system prompt. Claude
  Code's system prompt includes an `<env>` block with `Working directory`,
  git status, etc. near the top — and git status changes on **every turn**
  once the agent writes files, so the hash (and `project_key`) changed
  almost every request. Observed: 3 different `project_key`s within 20
  seconds of one agent's work, each spawning a throwaway `vllm_session` and
  defeating task-anchor/memory continuity entirely. Fixed by extracting
  `Working directory: ...` from the `<env>` block and hashing that instead
  — stable for the life of the Claude Code process, distinct per
  project/agent. Falls back to the old byte-prefix hash (with a warning
  logged) for non-Claude-Code clients whose system prompt has no env block.
- **Fixed: `flatten_block`'s `tool_use` clause** had the same
  `jiffy:encode` → iodata issue as the request-body fixes below, but in a
  function called from `estimate_tokens` (every request) and
  `vllm_compactor:format_msg` (every compaction). A realistic ~30KB `Write`
  tool call triggers `jiffy:encode` to return an iolist; `byte_size`/
  `binary:part` then `badarg`. This crashed during *reactive* compaction —
  not caught anywhere in `vllm_request`, so it escaped to `handle_proxy`'s
  outer catch → `raw_fallback` (no retry capability) → the same
  context-overflow error vLLM had already rejected was returned to the
  client unchanged. Fixed with `iolist_to_binary`; `handle_compact_retry`
  also now wraps the compact call in try/catch as defense-in-depth (degrades
  to trim-retry instead of escaping the loop on any future crash).
- **Fixed: task anchor lost after session restart.** If `vllm_session`
  restarts (idle timeout or crash) *after* a compaction has happened, the
  next request's `messages[0]` is the proxy's own compaction marker, not
  the real task. `anchor_from_messages/1` now detects this and recovers
  `ORIGINAL TASK: ...` from the structured summary instead.
- **Fixed: `byte_size`/`jiffy:encode` iolist crashes in the request path.**
  `jiffy:encode/1` can return `iodata()` (a list of binary chunks) once the
  encoded size crosses an internal threshold — verified: a realistic
  95-message/309KB session encodes to a 97-chunk iolist. `byte_size`
  requires a flat binary and `badarg`s on a list. Fixed in
  `vllm_request:loop` and `vllm_handler:raw_fallback` via
  `iolist_to_binary`, and `set_content_length` now uses `iolist_size`
  (accepts both shapes) as defense-in-depth.
- **Fixed: session-preprocess timeout shorter than compaction's own
  timeout.** `vllm_session:preprocess/2`'s `gen_statem:call` timeout now
  exceeds `gun_summary_timeout` — previously a legitimate in-progress
  compaction (up to 120s) could cause a concurrent/retried request to time
  out at 60s and fall back to **raw passthrough with an uncapped
  `max_tokens`**, guaranteeing a context-overflow rejection from vLLM.
  `try_preprocess` now also distinguishes decode failure (→ passthrough,
  nothing else possible) from session failure (→ degraded but still
  `cap_max_tokens` + full retry/compaction via `vllm_request:execute`).
- **TodoWrite/TodoRead results are exempt from tool-result truncation.**
  These carry the agent's own task checklist — exactly the state needed
  for task continuity — so they're never truncated regardless of size.
  Matched by `tool_use_id` back to the originating `tool_use` block.
- **Cowboy `idle_timeout`/`request_timeout`** now match
  `gun_stream_timeout` (default 300s). Previously cowboy's 60s default
  could close the client connection mid-stream during long generations.
- **`max_tokens_stops` / `request_crashes` stats** — the SSE pump sniffs
  for `"stop_reason":"max_tokens"`, and any uncaught crash anywhere in the
  handler is counted and returns a JSON error body instead of cowboy's
  empty-body 500.
- **`GET /sessions`** — debug endpoint listing every live per-project
  session with its task anchor, request count, and idle time.
- **Every forwarded request is logged**: `forwarding attempt=N
  max_tokens=X msgs=Y body_bytes=Z` — makes it trivial to confirm
  capping/compaction state without digging through crash dumps.

## Build

On the DGX Spark (needs hex.pm access for cowboy/gun/jiffy deps):

```bash
cd vllm_proxy_otp
rebar3 release
```

Or for development with auto-reload:

```bash
rebar3 shell
```

## Running it

The proxy now manages vLLM's own process directly (see "vLLM process
management" below) — there's no separate `vllm serve` command to run by
hand anymore when `vllm_managed=true` (the default).

```bash
./start.sh              # build + run in foreground (Ctrl-C stops everything
                         # cleanly, including vLLM — see terminate/2)
./stop.sh                # graceful stop (separate terminal / systemd)
./reload.sh               # hot-reload config/sys.config, no restart
./vllm-ctl.sh status       # combined proxy + vLLM + stats view
./vllm-ctl.sh vllm-restart # restart just vLLM, proxy keeps running
./vllm-ctl.sh logs vllm -f # tail vLLM's captured stdout/stderr
```

`vllm-ctl.sh` is the recommended day-to-day interface — see `./vllm-ctl.sh
help` for the full command list. It auto-detects whether the systemd unit
is installed and uses `systemctl` for start/stop/restart when it is,
falling back to the plain scripts otherwise. The `vllm-*`, `status`, and
`reload` subcommands always talk to the proxy's own HTTP API regardless
of how it's running.

## vLLM process management

By default (`vllm_managed=true` in `config/sys.config`) the proxy spawns
and supervises `vllm serve` itself, with every parameter — model path,
dtype, quantization, max-model-len, GPU memory utilization, tool-call
parser, thinking budget, port, etc — read from sys.config. This means:

- **One source of truth.** vLLM's `--port` always matches `vllm_port`
  (the same value the proxy itself connects to as a client) — they can't
  drift out of sync.
- **Automatic restart on crash**, with exponential backoff and a circuit
  breaker (gives up auto-restarting after `vllm_restart_max_in_window`
  crashes within `vllm_restart_window` — see Configuration table below —
  rather than burning GPU time relaunching something that keeps
  immediately OOM-crashing).
- **Clean shutdown.** `systemctl stop` / `./stop.sh` / Ctrl-C on
  `start.sh` all gracefully SIGTERM vLLM (escalating to SIGKILL after
  `vllm_stop_grace_ms` if it doesn't exit) BEFORE the proxy node itself
  exits — no orphaned GPU process left behind.
- **Captured, rotated logs.** vLLM's combined stdout/stderr is written to
  `log/vllm.log` with simple numbered rotation (`vllm_log_max_bytes` /
  `vllm_log_max_files`), independent of the proxy's own log.

Control endpoints (see "Endpoints" below for the full list):
`GET /vllm/status`, `POST /vllm/start`, `POST /vllm/stop`,
`POST /vllm/restart`, `GET /vllm/log?n=200`.

**If you'd rather manage vLLM yourself** (your own systemd unit, manual
launch, a different orchestration tool), set `vllm_managed=false` — the
proxy will only ever connect to `vllm_host:vllm_port` as a client, never
spawn/stop/restart it, and the `/vllm/*` endpoints will report
`"managed":false`.

**`vllm_bin`** must be resolvable: an absolute path, or a name found on
the proxy process's `$PATH`. systemd services often run with a minimal
`PATH` — if vLLM fails to start under systemd but works when launched
manually, check this first (`which vllm` in the same shell/user systemd
runs as, then set `vllm_bin` to that absolute path if it's not on
systemd's PATH).

## Configuration

All tunables are in `config/sys.config`. Key ones:

| Key                     | Default | Meaning                                              |
|-------------------------|---------|-------------------------------------------------------|
| `port`                  | 8002    | Listen port for Claude Code / agents                  |
| `vllm_host`/`vllm_port` | 127.0.0.1:8001 | Upstream vLLM                                  |
| `max_tokens_cap`        | 4096    | Hard output ceiling on every request                  |
| `safety_buffer`         | 768     | Spare tokens when trimming max_tokens on overflow — escalates per retry (base × attempt number) |
| `final_attempt_safety_buffer` | 4000 | Hard floor for the safety buffer on the final retry attempt |
| `max_attempts`          | 6       | Forwarding attempts before giving up (1 initial + 5 retries) |
| `max_compactions_per_request` | 2 | Reactive compactions allowed per request; 2nd+ pass halves keep_recent |
| `proactive_threshold`   | 90000   | Estimated tokens → compact before sending             |
| `compact_threshold`     | 110000  | Confirmed tokens (from vLLM error) → reactive compact |
| `keep_recent`           | 8       | Messages always kept verbatim (thinking preserved)    |
| `tool_result_max`       | 8000    | Chars — larger tool results truncated                 |
| `tool_use_input_max`    | 4000    | Chars — larger tool_use input fields (Write/Edit content) truncated |
| `old_text_max`          | 4000    | Chars — plain text content blocks outside keep_recent truncated |
| `chars_per_token`       | 2.7     | Calibrated from production data (~2.65 measured for code/tool-call-heavy content; was 3.5, tuned for English prose) |
| `max_concurrent_compactions` | 2  | Caps simultaneous compaction calls to vLLM across ALL agents |
| `compaction_acquire_timeout` | 60000 | ms — give up waiting for a compaction slot, fall back to trim-retry |
| `max_vllm_concurrent`, `resource_profiles` | 2, `#{}` | Per-project priority/concurrency — see "Resource scheduling" above |
| `federation_enabled`, `federation_peers` | false, `[]` | Multi-DGX capacity sharing — see "Federation" above |
| `gun_request_timeout`   | 300000  | ms — waiting for vLLM's initial response (headers)    |
| `gun_stream_timeout`    | 300000  | ms — ongoing SSE chunk pump once headers arrived       |
| `gun_summary_timeout`   | 120000  | ms — the proxy's own compaction-summary call to vLLM  |
| `client_timeout`        | 900000  | ms — cowboy's client-facing timeout; must exceed the proxy's own worst-case internal retry path |
| `memory_backend`        | trajrag | `trajrag` or `disabled` — set `disabled` to turn off all memory features |
| `trajrag_host`/`port`   | 127.0.0.1:7890 | Your TrajRAG server                             |
| `trajrag_max_steps`     | 20      | Max trajectory steps returned per memory query        |
| `external_routing_enabled` | false | Read model/endpoint routing decisions from an external router service instead of using vllm_host/port directly |
| `external_routing_field`  | `_route_endpoint` | Request field the external router sets with the target upstream URL |

**vLLM process management** (see "vLLM process management" above):

| Key                          | Default     | Meaning                                        |
|-------------------------------|------------|--------------------------------------------------|
| `vllm_managed`                | true       | Proxy spawns/supervises vLLM itself; `false` = connect-only, manage externally |
| `vllm_bin`                    | "vllm"     | Resolved via `$PATH` if not absolute              |
| `vllm_model_path`              | —          | e.g. `/home/fvllmp/models/qwen3-coder-next`        |
| `vllm_dtype`                   | bfloat16   |                                                    |
| `vllm_quantization`            | fp8        |                                                    |
| `vllm_max_model_len`           | 140000     |                                                    |
| `vllm_gpu_mem_util`            | 0.75       |                                                    |
| `vllm_served_model_name`       | Qwen3-Coder-Next |                                              |
| `vllm_tool_call_parser`        | qwen3_coder |                                                   |
| `vllm_trust_remote_code`       | true       |                                                    |
| `vllm_enable_auto_tool_choice` | true       |                                                    |
| `vllm_enable_prefix_caching`   | true       |                                                    |
| `vllm_enable_chunked_prefill`  | true       | Reduces time-to-first-byte on large prompts        |
| `vllm_max_num_batched_tokens`  | 4096       |                                                    |
| `vllm_thinking_budget`         | 2048       | Sent as `--override-generation-config`             |
| `vllm_extra_args`              | []         | Escape hatch — extra raw argv entries appended as-is |
| `vllm_stop_grace_ms`           | 15000      | Wait after SIGTERM before escalating to SIGKILL    |
| `vllm_restart_backoff_base/max`| 5000/120000| ms — auto-restart backoff after an unexpected crash, doubles each consecutive crash |
| `vllm_restart_max_in_window`   | 5          | Circuit breaker: give up auto-restart after this many crashes... |
| `vllm_restart_window`          | 600000     | ...within this many ms (10 min)                    |

**Logging**:

| Key                    | Default | Meaning                                                |
|-------------------------|--------|-----------------------------------------------------------|
| `log_dir`                | "log" | Directory for both `proxy.log` (kernel logger, rotated) and `vllm.log` (captured stdout/stderr, rotated) |
| `vllm_log_max_bytes`     | 52428800 (50MB) | vLLM log rotation threshold                      |
| `vllm_log_max_files`     | 5     | Rotated files kept (`vllm.log.1` .. `vllm.log.5`)         |

The proxy's own log (`log/proxy.log`) rotates via the standard OTP
`logger_std_h` file handler (10MB × 5 files, see the `kernel` section of
`sys.config`) — independent of vLLM's log above.

## TrajRAG integration notes

`vllm_trajrag.erl` is a thin HTTP client to a TrajRAG server (run
separately — see `docker-compose.yml` or `docs/SETUP_TRAJRAG_VLLM_ROUTER.md`
for how to stand one up). It expects:

- `POST /query` — `{"project_key": "...", "max_steps": 20, "include_outputs": true}`
  → `{"success": true, "summary": "..."}`
- `POST /insert` — `{"project_key": "...", "task_description": "...", "steps": [...]}`
- `GET /health`

**Verify these match your running TrajRAG setup** before enabling:

```bash
curl -s http://127.0.0.1:7890/health
curl -s -X POST http://127.0.0.1:7890/query \
  -H 'content-type: application/json' \
  -d '{"project_key":"test","max_steps":5,"include_outputs":true}'
```

All TrajRAG calls are wrapped in try/catch with short timeouts
(`trajrag_query_timeout`=8s, `trajrag_insert_timeout`=15s, async inserts).
If TrajRAG is down or returns garbage, the proxy logs a warning and
continues normally — memory features degrade gracefully to "off" rather
than blocking or crashing the session.

To disable memory entirely (no TrajRAG dependency at all), set
`{memory_backend, disabled}` in `sys.config`.

## Multi-agent usage

Point every Claude Code instance at the same proxy:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://localhost:8002",
    "ANTHROPIC_API_KEY": "dummy",
    "ANTHROPIC_AUTH_TOKEN": "dummy"
  }
}
```

Requests from different projects are automatically isolated by
`project_key` (derived from each project's CLAUDE.md / system prompt).
GPU access across concurrent agents is managed by `vllm_scheduler` —
see "Resource scheduling" below for priority/concurrency control per
project, and "Federation" for sharing capacity across multiple DGX
systems.

## Endpoints

- `GET /health` — proxy + vLLM + memory backend (TrajRAG) status
- `GET /stats`  — counters: `requests`, `compactions`,
  `proactive_compactions`, `reactive_compactions`, `thinking_strips`,
  `tool_truncations`, `tool_use_truncations`, `old_text_truncations`,
  `overflow_retries`, `max_tokens_stops`, `request_crashes`,
  `federated_requests`, `federated_requests_received`,
  `federation_fallback_to_local`,
  `last_input_tokens`, `last_estimated_tokens`, `last_real_output_tokens`,
  `last_input_pct`, `headroom_tokens`, `active_sessions`, `uptime_seconds`.
  `last_input_tokens`/`last_real_output_tokens` are REAL usage parsed from
  vLLM's responses (both streaming and non-streaming) — ground truth,
  updated on every successful request, useful for spotting
  `chars_per_token` drift against `last_estimated_tokens` over time.
- `GET /sessions` — per-project debug view: `project_key`, `task_anchor`,
  `request_count`, `compaction_count`, `last_est_tokens`, `idle_seconds`,
  `uptime_seconds` for each live `vllm_session`. Use this to confirm
  multiple agents are getting isolated sessions and that each one's task
  anchor looks correct.
- `GET /scheduler` — `scheduler` (in-flight/queue depth/priority-ordered
  queue), `profiles` (current `resource_profiles`), `federation_enabled`,
  `peers` (status/load of each configured federation peer, when enabled).
  Also doubles as the capacity signal peers poll for federation routing
  decisions — no separate endpoint needed.
- `GET /dashboard` — live React dashboard (vLLM status, proxy stats,
  per-project resource cards, scheduler queue, federation peers with a
  reserve-allocation slider, recent vLLM log, and controls for
  reload/start/stop/restart). Open directly in a browser:
  `http://localhost:8002/dashboard`
- `GET /vllm/status` — `managed`, `status` (disabled/stopped/starting/
  running/stopping/crashed), `os_pid`, `uptime_seconds`, `last_exit_status`,
  `restart_count_in_window`, `log_path`
- `POST /vllm/start` / `POST /vllm/stop` / `POST /vllm/restart` — vLLM
  lifecycle control; each returns `{"result": ..., "status": {...}}`.
  No-ops (return cleanly, don't error) when already in the target state.
  Return `{"result":{"error":"not_managed"}}` if `vllm_managed=false`.
- `GET /vllm/log?n=200` — tail of vLLM's captured stdout/stderr (from the
  in-memory ring buffer, not a file read — instant even for huge log files)
- `POST /admin/reload` — hot-reload `config/sys.config` live, no restart
  (see "Running it" above; doesn't restart vLLM itself)
- everything else — proxied to vLLM (or, when a request bears valid
  `X-Proxy-Auth`/`X-Proxy-Preprocessed` headers and `federation_enabled=
  true`, treated as a trusted peer request and routed straight to the
  local scheduler, skipping local preprocessing — see "Federation" above)

## Testing notes

Pure preprocessing logic (`vllm_preprocess`), the compaction prompt
builder (`vllm_compactor`), and the full `vllm_session` gen_statem
lifecycle (including registry reuse, memory injection, thinking-strip with
`keep_recent`, tool truncation, and JSON round-trip via jiffy) have been
verified against realistic sample data. All 12 modules compile cleanly
under OTP 25.

The cowboy/gun HTTP layer (`vllm_handler`, `vllm_upstream`) uses standard,
stable APIs (`cowboy_router:compile`, `cowboy:start_clear`,
`cowboy_req:reply/stream_reply/read_body`, `gun:open/post/await/await_body`)
but could not be end-to-end tested in this environment due to apt package
version mismatches. **Run a quick smoke test on the DGX** after building:

```bash
rebar3 shell
# in another terminal:
curl http://localhost:8002/health
curl http://localhost:8002/stats
curl -X POST http://localhost:8002/v1/messages?beta=true \
  -H 'content-type: application/json' \
  -d '{"model":"Qwen3-Coder-Next","max_tokens":100,"stream":false,
       "messages":[{"role":"user","content":"say hi"}]}'
```

## Deploying as a systemd service

```bash
cd vllm_proxy_otp
rebar3 release            # NOT `rebar3 as prod release` — rebar.config already
                           # sets relx mode=prod at the top level, so a plain
                           # release lands at the path the unit expects:
                           # _build/default/rel/vllm_proxy/bin/vllm_proxy
./install-service.sh      # substitutes the REAL path this repo lives at into
                           # the unit file and installs it — see below
sudo systemctl enable --now vllm-proxy-otp
journalctl -u vllm-proxy-otp -f
```

`vllm-proxy-otp.service` uses a `__VLLM_PROXY_DIR__` placeholder instead
of a hardcoded path (`WorkingDirectory`, `Environment=
VLLM_PROXY_CONFIG_FILE`, `ExecStart`, `ExecStop`, `Documentation`).
`install-service.sh` derives the real path from wherever IT is actually
run from and substitutes it in — copying the unit file by hand (or
checking it in with a hardcoded path) is a common source of
**`status=203/EXEC`** failures the moment the repo is cloned or moved to
a different directory than whatever was assumed when the file was
written. The installer also checks the release binary actually exists
and is executable *before* installing, so a missing `rebar3 release`
step fails with a clear message instead of systemd silently restart-
looping. After installing, sanity-check the substituted paths with:

```bash
systemctl cat vllm-proxy-otp
```

Once running, `./vllm-ctl.sh status` (or any of its other subcommands)
works the same whether the proxy is running under systemd, manually via
`start.sh`, or in a `rebar3 shell` session — they all just talk to the
proxy's own HTTP API.

**Already have a unit installed showing `status=203/EXEC` / "activating
(auto-restart)"?** That means systemd couldn't execute the path in
`ExecStart` at all — almost always either a path mismatch (re-run
`./install-service.sh`, which fixes this by construction) or the release
was never built (`rebar3 release` first). Diagnose directly:

```bash
sudo systemctl stop vllm-proxy-otp
systemctl cat vllm-proxy-otp | grep -E 'ExecStart|WorkingDirectory'
ls -la _build/default/rel/vllm_proxy/bin/vllm_proxy   # must exist + be executable
./install-service.sh
sudo systemctl daemon-reload
sudo systemctl restart vllm-proxy-otp
```

`systemctl stop` gracefully takes vLLM down too (when `vllm_managed=true`)
via `vllm_proc`'s `terminate/2` — no separate step needed, and no
orphaned GPU process left behind even on `systemctl restart`.
