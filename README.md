# FVLLMP: Federated Virtual Large Language Models with Memory and Pearl

**FVLLMP turns an NVIDIA DGX Spark into a node of a federation of independent
machines.** Each node runs local language models with agent memory for its
owner's programs and agents. Nodes lend each other GPU time when one is full,
and run each other's tasks, under a Charter every owner signs. There is no
central server: each link is an agreement between two owners.

- **On the node:** agents and programs send ordinary chat requests to one
  endpoint, pearl. FVLLMP picks the memory that is actually related, adds it to
  the request, runs it on the local model, and remembers what is worth
  remembering.
- **Between nodes:** requests overflow to a partner's spare slots; tasks run on
  partners' machines in sandboxes; alerts pass from node to node. Every
  request is checked against the Charter.
- **Owned by its owner:** a node takes no work from anyone until its owner
  allows it, and works only with the nodes its owner chose.

```
agent ─► pearl-erl :8500 ─────────────► vllm-proxy :8002 ─► vllm-server :8001 (the coder)
 token    │  semantic router,             │ scheduler,        vllm-embedder :8004 (nomic-embed-text)
          │  images ─► vision model       │ model_registry ─► vllm-server-vision :8005 (vision)
          │                               │ federation ─────► partners' vllm-proxy (pinned TLS, :8402)
          │                               │ charter check ──► vllm-guard :8006 (Qwen3Guard)
          └─► hybrid-memory-proxy :9000 ─► task_memory (inside the proxy)
                                          ├► mem0 :9100        facts per project
                                          ├► letta :9103       conversation turns
                                          ├► lightrag :9104    documents
                                          ├► graphiti :9105    entity graph (falkordb)
                                          └► codebase-memory :9106
fed_tasks — the federation task runner (GA4GH TES), sandboxed, rootless Docker
stack-dashboard :9200 — status, projects and limits, live traces, memory views
ui-gate — the login in front of every web port except pearl's
```

**The layers.** FVLLMP is part of a larger stack of independent layers:
- **Layer 0, the machine,** and **Layer 1, FVLLMP itself** (the node and the
  federation): this repository.
- **Layer 2, development teams of AI agents and their independent audit:**
  being prepared for publishing, planned for January 2027.
- **Layer 3, agents that own a device or a software component** (they monitor
  it, maintain it and propose improvements): published as eagent,
  [github.com/quanterall/eagent](https://github.com/quanterall/eagent).

**Early release.** FVLLMP runs on its first nodes, and every part of the
installer is tested, but the first complete install on a new DGX Spark from
this repository is not yet confirmed. If you try it, tell us how it went in a
[GitHub issue](https://github.com/quanterall/fvllmp/issues).

## Running a node, and joining the federation

**One command,** as a user with `sudo`, on a DGX Spark with DGX OS:

```bash
git clone https://github.com/quanterall/fvllmp.git
sudo bash fvllmp/setup.sh
```

It takes you through six steps, and each can be run again or alone:
1. **install** the node: the models, the agent memory, pearl, the gate, the task runner;
2. make your **owner key**, protected by a passphrase only you know;
3. read and sign the **Charter**, and turn its check on;
4. prepare your node's **test application**;
5. **join** a partner: exchange cards and compare fingerprints, owner to owner;
6. send a **test task** that runs on your partner's node.

**[docs/GETTING-STARTED.md](docs/GETTING-STARTED.md) is the guide:** what you need, what each step asks, finding a
partner, and what to do if something stops. `sudo bash fvllmp/setup.sh status` shows where your node stands.

**The Charter** ([docs/charter/CHARTER.md](docs/charter/CHARTER.md)) is based on the Universal Declaration of Human
Rights. Every owner signs it, and a member node checks each request against it.

**There is no central server:** each link is an agreement between two owners, and a node takes no work from anyone
until its owner allows it. How the federation works: [docs/FEDERATION-DESIGN.md](docs/FEDERATION-DESIGN.md) (the
design), [docs/FEDERATION.md](docs/FEDERATION.md) (operating it), [docs/JOINING.md](docs/JOINING.md) (joining, step
by step), [docs/TASKS-INTERFACE.md](docs/TASKS-INTERFACE.md) (tasks for your own applications),
[docs/LAB-NODE.md](docs/LAB-NODE.md) (the installer's stages),
[docs/UPGRADE.md](docs/UPGRADE.md) (upgrading and rolling back), [docs/THREAT-MODEL.md](docs/THREAT-MODEL.md) (what
is protected, by cryptography or by a model's judgement).

**On an existing installation,** `./deploy.sh` (as the `fvllmp` user, in `/home/fvllmp/dgx-spark`) rebuilds and
restarts what changed. It is staged and idempotent: each stage waits until its services are healthy, so a failure
names the stage that broke. `.env` holds the secrets (never committed, mode 600).

## Access

**pearl (:8500)** is published on every interface (this host, containers
through `host.docker.internal`, the LAN and the VPN) and checks a client
token on every request except `GET /health`:

- send `Authorization: Bearer <token>` (OpenAI SDKs: the API key) or
  `x-api-key: <token>` (Anthropic SDKs);
- a token is limited to the cwd paths it was issued for (exact match), or
  `any`. A token for one project gets 403 for another project's cwd;
- `/stats`, `/routing/recent` and `/admin/*` need an admin token.

Tokens are managed with `maintenance/pearl_token.sh`; pearl stores only
their SHA-256, in `pearl_erl/auth/tokens.config` (gitignored):

```bash
maintenance/pearl_token.sh add shop /home/alice/shop   # prints the token once
maintenance/pearl_token.sh list
maintenance/pearl_token.sh revoke shop
maintenance/pearl_token.sh mode enforce          # off | warn | enforce
```

In `warn` mode requests without a valid token are still served but logged
(`pearl_auth: ... served without a valid token`, with the project's cwd) and
counted in `/stats` (`auth_anonymous`), and `/routing/recent` shows each
request's `client`: the way to move existing clients to tokens without an
outage. `enforce` answers them 401.

**Every other web port** (9200 dashboard, 9000, 9100, 9103-9111, 7890,
8002, 7777) goes through **ui-gate**, an nginx on the host network. The
services publish only on 127.0.0.1:1xxxx; the gate listens on their usual
port:

- from this host (loopback) everything works without a login, as before;
- from anywhere else the browser is sent to `/__fvllmp/login` (user
  `UI_GATE_USER`, password `UI_GATE_PASSWORD` in `.env`), which sets a
  cookie for 30 days. Cookies belong to the host, not the port, so one login
  covers every port, the dashboard's embedded UIs included.
  `/__fvllmp/logout` logs out;
- `maintenance/ui_gate_password.sh` rotates the password (and logs every
  browser out).

falkordb (9101) and mqtt (9102) speak no HTTP and listen on loopback only.
vllm-server (8001) and vllm-embedder (8004) join the gate once they are
recreated (`ui_gate/servers/vllm.conf.off` says how).

Limits: plain HTTP, so the password, the cookie and tokens cross the network
in clear. Use the VPN (or an SSH tunnel) from networks you do not trust.
Local users of this host reach every loopback port without a login.

## Connecting a client

Send a normal chat request to pearl with your token:

- `POST http://<host>:8500/v1/chat/completions` (OpenAI format), or
- `POST http://<host>:8500/v1/messages` (Anthropic format).

Streaming, tool calls and tool results work in both. pearl sets `model`
itself. Put a line `cwd: /path/to/project` in the system prompt: pearl
derives the project key from it (`proj_` + the first 8 bytes of
SHA-256 of `cwd:<path>`), and vllm-proxy names the project after the last
path segment. Memory and limits are per project, and the token must be
allowed for that path.

From another Docker network, add
`extra_hosts: ["host.docker.internal:host-gateway"]` and call
`http://host.docker.internal:8500`.

## What happens to a request

1. **Routing.** A request carrying a picture skips all of this and goes
   straight to the vision model (see Vision below) — an image has one
   correct destination whatever its text says. Otherwise pearl takes the
   latest message a human wrote (not tool output, not harness scaffolding
   such as Hermes notices or `<system-reminder>` blocks), embeds it, and
   compares it with each route's examples. A route scores as its closest
   example and must reach its `min_score` (or
   `semantic_similarity_threshold`, 0.6). No match means no memory is read
   or written; the model is the same either way.
2. **Memory read.** The route's store is searched. Stores return only
   results with similarity ≥ 0.62 (keyword fallback ≥ 0.75), so nothing is
   injected when nothing is related. task_memory is shared across projects
   except for projects on `task_memory_isolated_projects` (the test
   simulation's, and those a site adds), which only see their own records. The coding
   route (claude_code) also reads the project's own code (`also_read`,
   see Code search); when both answer, each part is labelled.
3. **Generation.** vllm-proxy admits the request by priority and slot
   limits (global slot count and per-project `resource_profiles`).
4. **Memory write.** Only a final answer is written, never a reply that
   just calls tools. mem0 does not store the exchange itself: a background
   worker asks the model which durable facts it states and stores those.

## Code search

codebase-memory (:9106) keeps one index per project and answers a search
only with the calling project's code: a project it does not index gets
nothing, so no project is handed another's source.

- `CBM_PROJECTS` in `docker-compose.yml` lists `cwd=mount` pairs: the cwd
  clients send (the path pearl hashes into the project key) and where that
  tree is mounted in the container. A node starts with an empty
  `/workspace`; to index a project, mount its tree read-only and set the
  pairs, in a compose override of your own (`docker-compose.override.yml`).
- It indexes at startup, then every `CBM_REINDEX_S` (300 s) re-reads only
  changed files; `POST :9106/api/index` runs a pass at once.
  `GET :9106/api/stats` shows files, chunks and the indexer per project.
- Chunks are 60-line windows embedded with nomic-embed-text; a result must
  score ≥ 0.68 (`CBM_MIN_SCORE`, calibrated on this repo), so unrelated
  questions inject nothing.
- Secret-looking files (`.env*`, `*token*`, `*secret*`, keys, htpasswd) are
  never opened.

## Backend UIs

- **OpenMemory** (:9111, API :9110): mem0's OpenMemory with its own store,
  separate from the mem0 pearl uses (see its data on the dashboard's
  Memory Backends → mem0). It runs on the local models, set in its
  Settings (Qwen3-Coder-Next, nomic-embed-text), through vllm-proxy's
  `/stateless/v1`; its database is on the `openmemory_data` volume. Around
  the vendor image: the vector database answers to `mem0_store` (the image
  hard-codes that name), and the `openmemory` collection was created with
  768 dimensions (the image would make 1536). Changing the embedder in its
  Settings needs a new collection of the new size. Memories get no
  categories: the image's categorizer calls an OpenAI-SDK method its bundled
  SDK lacks and fails before sending anything (the `gpt-4o-mini` alias below
  is ready for an image that fixes it). Its delete is a soft delete; the
  vectors stay in qdrant.
- **Letta ADE**: Letta hosts the ADE at https://app.letta.com; this server
  (:9109) is only its backend. An https page may call `http://localhost`
  but not a LAN address, so connect through a tunnel:
  `ssh -N -L 8283:127.0.0.1:19109 fvllmp@<host>`, then add the server
  `http://localhost:8283` in the ADE (no password). Create agents with
  `openai-proxy/Qwen3-Coder-Next`; `letta/letta-free` is Letta's hosted
  model. This server's data is separate from the letta store pearl uses
  (:9103).

## Dashboard (http://&lt;host&gt;:9200)

Grouped pages: **Overview** (status, Projects), **Architecture**,
**Routing & Inference**, **Memory Proxy**, **Memory Backends**, **Backend
UIs** (each backend's own UI), **Tests**.

- **Projects** — usage per project (requests, slot time, queue waits,
  503s; survives restarts), memory per project, and the limits: priority,
  slots, output cap per project and the global slot count. Saved limits
  live in `/app/state` (proxy_state volume) and take precedence over
  `sys.config`.
- **Tests → Live Trace** — follow a request step by step across pearl,
  the memory proxy and vllm-proxy, with the memory that was injected.
  Trace mode (pearl `POST /admin/trace {"minutes": N}`) traces every
  request; a test request from the page is always traced and does not
  write memory unless allowed.

## Vision

Send an image to pearl the way you would send one to any Messages API
(`{"type": "image", ...}`) or chat-completions endpoint
(`{"type": "image_url", ...}`). pearl notices the block before any text
routing runs and routes the whole conversation to
`Qwen2.5-VL-7B-Instruct` — once a conversation contains a picture it stays
with the vision model, because an image five turns back is still in the
payload and still unreadable to a text model. No memory is read or written
for these turns: nothing in this stack stores pictures, and a caption
stripped of its image is not worth remembering.

The service runs permanently, as part of the default set.

```bash
maintenance/vision.sh status   # what is running, how much room is left
maintenance/vision.sh check    # would it fit right now?
maintenance/vision.sh test     # a real image end to end through pearl
maintenance/vision.sh up       # preflight, then start
maintenance/vision.sh down     # give the memory back
```

### Why 7B on our first node

Everything on a DGX Spark shares ONE 119.63 GiB pool (GB10: the CPU and GPU
are the same physical RAM), and the owner's other containers have to keep
running alongside. Measured from the models' own startup logs:

| | GiB |
|---|---|
| Device total | 119.63 |
| qwen3-coder-next weights (fp8) | 75.04 |
| its activation + CUDA graph | 2.09 |
| its KV cache (`VLLM_MAIN_KV_CACHE_BYTES`) | 7.50 |
| nomic-embed-text (a pooling model — vLLM gives it no KV cache) | ~0.30 |
| vision weights + activation + graph | 7.68 |
| its KV cache (`VLLM_VISION_KV_CACHE_BYTES`) | 2.00 |
| **left for the OS and every other container** | **~25.00** |

Weight and activation rows are read from the models' own startup logs, not
estimated.

**Both KV caches are pinned in bytes rather than sized by
`gpu-memory-utilization`.** Utilization sizes the cache from whatever
happens to be free when a container starts, so identical config produced
12.65 GiB of coder KV on one boot and 10.74 on another — how much memory
was left for everything else became a function of boot ordering.
The first time all three models ran together, the host pushed 9 GB into
swap. Pinning makes the split deterministic:

- coder 7.5 GiB = 319,242 tokens = 2.28 requests at the full 140k context
- vision 2.0 GiB ≈ 37k tokens ≈ 2.2 requests at the full 16k context

against a `max_vllm_concurrent` of 2. vLLM preempts and recomputes under KV
pressure rather than failing, so these are throughput floors, not
correctness limits. `VLLM_MAIN_GPU_UTIL` stays at 0.70 as an upper bound.

7B is not a consolation prize for the two jobs it has: ~94.5 DocVQA and
~864 OCRBench against the 72B's ~96.4 and ~885 covers invoice OCR, and
the spatial grounding an AR application needs is native to every size in this
family. 3B-AWQ would save 3 GiB but drops noticeably on small text and
dense tables — precisely what an invoice is.

**Known limit.** vllm-proxy's compaction thresholds
(`proactive_threshold` 90000, `compact_threshold` 110000) are global and
sized for the coding model's 140k context, not the vision model's 16k.
Images are counted in the size estimate (`image_token_estimate`, ~1600
tokens each — their base64 payload is ~200x what the model charges, so
they cannot be costed as text), but a visual conversation that outgrows
16k is compacted reactively, on vLLM's own overflow error, and compaction
flattens messages to text — the images in the compacted span are lost.
`--limit-mm-per-prompt` caps a request at 4 images, which keeps the two
real workloads well inside the window.

**The larger checkpoints** (`Qwen2.5-VL-32B-Instruct-AWQ` at 19.3 GiB,
`Qwen2.5-VL-72B-Instruct-AWQ` at 41 GiB) are on disk and deliberately not
registered. 32B fits only with little else running; 72B cannot
be co-resident with the coding model at any setting. Both become
available once a DGX is dedicated to vision — see Federation. Switching
then means changing one model name in `pearl_erl/config/sys.config`.

## The federation, in practice

Each node keeps its own memory, and its own users come first. When a node is
full, vllm-proxy offloads to partners' shared slots; contributions are counted
and balanced over time, never paid for. See
[docs/FEDERATION.md](docs/FEDERATION.md) for the settings, TLS between owners,
alerts and tests.

## Configuration

| What | Where |
|---|---|
| Routes, examples, thresholds | `pearl_erl/config/sys.config` (`semantic_routes`, `min_score`, `semantic_similarity_threshold`) |
| Vision model, image routing | `pearl_erl/config/sys.config` (`vision_model`); `.env` (`VLLM_VISION_*`); `maintenance/vision.sh` |
| Client tokens, auth mode | `pearl_erl/auth/tokens.config` via `maintenance/pearl_token.sh` |
| Memory relevance, isolation | `hybrid_memory_proxy/config/sys.config` (`task_memory_min_score`, `task_memory_isolated_projects`); env `MEM0_MIN_SCORE`, `LETTA_MIN_SCORE` |
| Models, limits, scheduling | `vllm_proxy_otp/config/sys.config` (`model_registry`, `max_vllm_concurrent`, `resource_profiles`); dashboard-saved values in `/app/state` win |
| Gated ports | `ui_gate/servers/*.conf` and the `127.0.0.1:1xxxx` publishes in `docker-compose.yml` |
| Secrets, GPU memory split, timezone | `.env` |
| A site's own projects, routes, profiles | each service's `config/site.config` (empty; a site mounts its own in `docker-compose.override.yml`) |

vllm-proxy for tools that call it directly (not through pearl): a client
that cannot add `"_stateless": true` to its requests uses the base URL
`http://vllm-proxy:8002/stateless/v1` (so one-shot calls sharing a system
prompt are not merged into one session); `/v1/embeddings` is always
stateless, and a `dimensions` field is dropped (nomic-embed-text has one
size, 768). A `model_registry` entry may carry `model =>` the name its
endpoint serves, to alias a hard-coded name (`gpt-4o-mini` →
Qwen3-Coder-Next for OpenMemory's categorizer).

Config files are bind-mounted: restart the service after editing, or
`POST :8002/admin/reload` for vllm-proxy (which re-applies the
dashboard-saved limits afterwards).

Most `sys.config` files are mounted as single files. Most editors save by
writing a new file and renaming it over the old one, and a running
container keeps seeing the old file. So an in-place reload (vllm-proxy's
`/admin/reload`) can re-read stale content; a restart mounts the new file.
ui-gate avoids this by reading its config from the mounted `ui_gate/`
directory; reload it with
`docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -s reload`.

## Tests and maintenance

- `tests/agent_simulation.py` — 1 Hermes + 5 Claude Code agents through
  pearl, then every backend directly. Runs under isolated test projects
  and deletes all it wrote at the end (`--keep-data` to keep it). Also on
  the dashboard's Test Runner.
- `tests/agent_loop_test.py` — tool-use conversations in both API formats,
  buffered and streamed.
- The test scripts send `PEARL_TOKEN`, else `PEARL_ADMIN_TOKEN` from `.env`
  (`tests/fvllmp_auth.py`).
- pearl unit tests: `cd pearl_erl && rebar3 eunit`.
- Every store has a delete-by-owner endpoint (used by the simulation):
  `POST :9000/memory/task_memory/delete {project_key}`,
  `:9100/api/memory/delete {user_id}`, `:9103/api/memory/delete {user_id}`,
  `:9104/api/documents/delete {doc_id}`, `:9105/api/memory/delete {user_id}`,
  `:7890/api/delete {project_key}`.

**vllm-proxy gotcha:** it runs as an embedded-mode release, which loads
only the modules listed in its boot script. If `/app/releases` were ever a
volume again, a rebuild would keep the old boot script and new modules would
not load. Check new modules with `code:is_loaded/1` after a deploy.

## Licence

Apache-2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Copyright Quanterall.
Security reports: [SECURITY.md](SECURITY.md). Contributions:
[CONTRIBUTING.md](CONTRIBUTING.md).
