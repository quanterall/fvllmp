# The FVLLMP federation

DGX Sparks, each running the full FVLLMP stack, lend each other GPU time
when one of them is full. The examples are the first two nodes, DGX-A and
DGX-B, on a VPN (10.0.0.0/24 here).

| | DGX-A | DGX-B |
|---|---|---|
| Address (VPN) | 10.0.0.1 | 10.0.0.2 |
| Stack | FVLLMP | FVLLMP (to install by hand) |
| Model | Qwen3-Coder-Next, 140k context | same |
| vLLM | pinned to v0.26.0 in docker-compose.yml | same (was 0.21.0 standalone) |

Round trip between the two over the VPN: about 44 ms.

## Decisions (11 Sep 2026)

- Each DGX keeps its own memory. Nothing is synchronised between them.
- Local agents come first. Each DGX shares part of its generation slots
  with the other; the rest serve only its own agents.
- Overflow only: a request goes to the other DGX only when it would wait on
  its own: every slot busy, or its project at its own slot limit.
- What a DGX lends depends on the model (see below).
- DGX-B gets the full stack, installed by hand; its standalone vLLM on
  :8001 is replaced (nobody depends on it).

## How it works

- An agent calls pearl on its DGX; pearl calls that DGX's vllm-proxy. The
  session, compaction and memory stay on that DGX.
- When a request would wait on that DGX (every slot busy, or its project
  at its own slot limit; `federation_prefer_local`) and the other DGX lends a
  free slot for its model, vllm-proxy sends the prepared request
  to the other DGX's vllm-proxy (its gate's :8402, TLS) with `X-Proxy-Auth`; the answer
  streams back. If that fails, the request runs locally after all.
- The receiving DGX schedules it as the project **federation:<model>**:
  priority 1, below every local project, and at most that model's shared
  slots (`federation_share`; at least one slot always stays local). Waiting
  local requests are admitted first.
- Each DGX reports the free shared slots per model on `/scheduler`
  (`federation.models`); the other polls it every 5 s and only sends a
  request when its model has a free one. Between two polls it counts what
  it has already sent, so a burst sends no more than the free slots the
  last poll reported.
- A slot is held until the answer is complete. A streamed answer — and
  the coding agents stream every request — keeps its slot until its last
  chunk, on the DGX that runs it and in the shared slot it holds there.
- If the other DGX turns out busy after all (its queue for the shared slot
  times out: 503) or cannot be reached, the request runs locally.
- Embeddings, routing and other stateless calls never leave their DGX.
- Other DGXs reach this one only on the gate's :8402 (TLS with pinned
  certificates, "TLS between owners"), only on `/v1/…` and `/scheduler`, and
  only with their member token; vllm-proxy checks the token again. :8002 is
  for logins only (since 2026-11-01).
- The Projects page shows a **federation:Qwen3-Coder-Next** row: what the
  other DGX used here. Its priority and slots can be edited there like any
  project (the cap still leaves one slot local).
- Live Trace shows `offloaded_to` on vllm-proxy's admission step when a
  request ran on the other DGX.

## How much each model lends

Set in `federation_share`, in slots: the committed default in
vllm_proxy_otp/config/sys.config, changed per DGX with
`maintenance/federation.sh lend <model> <slots>` (see "Each DGX's own
settings").

| Model | Lent | Why |
|---|---|---|
| Qwen3-Coder-Next | 1 slot | vLLM's KV cache is pinned at 7.5 GiB (`VLLM_MAIN_KV_CACHE_BYTES`): 319,242 tokens, 2.28 requests at the full 140k context. vllm-proxy runs 2 at once, so 1 is lent and 1 stays local. |
| nomic-embed-text | none | Embeddings are stateless and take milliseconds (32 chunks in 0.1 s); the VPN round trip alone is 44 ms. Each DGX has its own embedder, and routing and memory need it locally. |
| Qwen2.5-VL-7B-Instruct | placed on DGX-B; DGX-B lends 1 slot | DGX-A no longer has room for it next to the coder model and the other projects on that host; it moves to DGX-B, which lends it to DGX-A (see "A model that lives on one DGX"). |

A model not listed is never lent.

### The larger vision models

Two AWQ checkpoints sit in `MODEL_PATH` and are in no `model_registry`:

| | Weights | Why not local |
|---|---|---|
| `Qwen2.5-VL-32B-Instruct-AWQ` | 19.3 GiB | Fits only by stopping the owner's other services, which has to keep running. |
| `Qwen2.5-VL-72B-Instruct-AWQ` | 41.0 GiB | 41 + qwen3-coder-next's 75 exceeds the 119.63 GiB device. Impossible at any `gpu-memory-utilization`. (4-bit, but `config.json`'s `modules_to_not_convert` keeps the vision tower in bf16.) |

`Qwen2.5-VL-7B-Instruct-AWQ` (6.5 GiB) runs locally instead and covers
what is actually asked of it today — invoice OCR and image
recognition.

This is exactly the case federation exists for. With three DGX connected,
dedicate one to vision:

1. On that DGX, point `vllm-server-vision` at the bigger checkpoint —
   `VISION_MODEL_NAME=Qwen2.5-VL-72B-Instruct-AWQ`,
   `VLLM_VISION_SERVED_NAME=Qwen2.5-VL-72B-Instruct`, and
   `VLLM_VISION_GPU_UTIL` around 0.42 — and do not run the coding model
   there.
2. Register the served name in that DGX's `model_registry` and give it
   slots in its `federation_share`. A DGX dedicated to vision can lend
   most of them, unlike the borrowed corner the 7B runs in today.
3. On the other DGX, point `vision_model` in
   `pearl_erl/config/sys.config` at the new name.

Nothing else changes. pearl only ever picks a model NAME; vllm-proxy
decides where that name runs — the local 7B, or the peer's 72B. Until
then `vision_model` stays on the 7B, which is a real model serving real
requests, not a placeholder.

## A model that lives on one DGX

Overflow shares a model both DGX run. A model only one of them runs — the
vision model, once this DGX no longer has room for it — is *placed* on the
other: its `model_registry` entry names the peer instead of an endpoint.

```sh
# DGX-A
maintenance/federation.sh place Qwen2.5-VL-7B-Instruct dgx-b
# DGX-B: keeps sys.config's endpoint, and lends the model's slots
maintenance/federation.sh lend Qwen2.5-VL-7B-Instruct 1
```

which writes, in each DGX's `local.config`:

```erlang
%% DGX-A
{model_registry, #{<<"Qwen2.5-VL-7B-Instruct">> => #{peer => <<"dgx-b">>}}}.
%% DGX-B
{federation_share, #{<<"Qwen2.5-VL-7B-Instruct">> => 1}}.
```

- Every request for a placed model goes to that peer, however idle this
  DGX is, streamed or not, over the same link and token as overflow. No
  local slot is taken: the work runs on the peer's GPU, in its share.
- If the peer cannot be reached (or federation is off, or the peer is not
  configured), the caller gets a 503 `model_unavailable` naming the model
  and the peer. It is never answered by a model that runs here instead.
- A request that arrived from a peer is never placed again, so two DGX
  cannot pass one back and forth.
- `GET /routing/targets` shows the model's endpoint as `peer:dgx-b`;
  `/stats` counts `placed_requests` and `placed_unavailable`.

## Each DGX's own settings

`vllm_proxy_otp/config/sys.config` is committed, so it is the same on every
DGX. What differs per DGX is in `vllm_proxy_otp/federation/local.config`
(gitignored, next to `peers.config`, mounted into vllm-proxy), applied over
sys.config when vllm-proxy starts and on `POST /admin/reload`. One
`{Key, Value}.` per line; `model_registry` and `federation_share` are
merged per model, so a line names only the model that differs. Any other
key replaces the sys.config value.

Write it with `maintenance/federation.sh`, not by hand:

| Command | Line it writes |
|---|---|
| `enable` / `disable` | `{federation_enabled, true}.` |
| `place <model> <peer>` | `{model_registry, #{<<"model">> => #{peer => <<"peer">>}}}.` |
| `place <model> local` | removes that line |
| `lend <model> <slots>` | `{federation_share, #{<<"model">> => slots}}.` |
| `compute-only` | `{memory_backend, disabled}.` and `{trajrag_enabled, false}.` — for a DGX that only runs models, without the memory services |
| `show` | prints peers (tokens hidden) and local.config |

Then `docker compose up -d --no-deps --force-recreate vllm-proxy`. The
proxy log says `vllm_config: /app/federation/local.config sets [...]`; an
unreadable file is logged as an error and the DGX runs on sys.config alone.

The two DGX, as planned:

| | DGX-A (10.0.0.1) | DGX-B (10.0.0.2) |
|---|---|---|
| Runs | coder, embedder, memory stack, code graph | coder, **vision**; vllm-proxy and ui-gate — no embedder, no memory stack (`compute-only`) |
| local.config | `enable`, `place Qwen2.5-VL-7B-Instruct dgx-b` | `enable`, `lend Qwen2.5-VL-7B-Instruct 1`, `compute-only` |
| Lends | coder 1 slot (sys.config) | coder 1 slot, vision 1 slot |
| peers.config | `peer dgx-b https://10.0.0.2:8402 <token>` (pinned) | `peer dgx-a https://10.0.0.1:8402 <token>` (pinned) |

DGX-B measured 2026-10-10, ComfyUI stopped: coder 75.04 GiB + 7.5 GiB KV,
vision 6.67 GiB + 2 GiB KV — 10 GB left. No embedder (embeddings are never
lent, and nothing on DGX-B uses one) and no memory stack. Started service by
service, never with a bare `docker compose up`:
`docker compose up -d --no-deps vllm-server vllm-server-vision vllm-proxy ui-gate`.

DGX-A measured 2026-10-08 with the coder, the embedder and the rest of the
stack up: ~9–10 GB left, with other projects' services partly in swap —
no room for the vision model's ~11 GB. DGX-B, with nothing else on it,
has room for all three models.

## Installing FVLLMP on DGX-B (by hand)

1. Stop the standalone vLLM that serves :8001 today.
2. Get the code: clone `https://github.com/quanterall/fvllmp`, branch `main`,
   into the home of the user who will run it.
3. Create `.env` from `.env.example` and set at least:
   - `MODEL_PATH=/home/fvllmp/models`, `MODEL_NAME=Qwen3-Coder-Next`
     (where the model already is);
   - the embedding model: `nomic-embed-text` under `MODEL_PATH`
     (`huggingface-cli download nomic-ai/nomic-embed-text-v1.5 --local-dir …`);
   - the vision model: `Qwen2.5-VL-7B-Instruct-AWQ` under `MODEL_PATH`
     (6.5 GiB; copy it from DGX-A's `/home/fvllmp/models/` with rsync over
     the VPN, or download `Qwen/Qwen2.5-VL-7B-Instruct-AWQ`). The `.env`
     values for it (`VISION_MODEL_NAME`, `VLLM_VISION_*`) stay as in
     `.env.example`, as do the pinned KV caches
     (`VLLM_MAIN_KV_CACHE_BYTES`, `VLLM_VISION_KV_CACHE_BYTES`), so both
     DGX serve the same models with the same caches;
   - `FVLLMP_HOST=10.0.0.2`;
   - `ENABLE_CODE_GRAPH=false`, unless DGX-B should run its own code graph
     (the code graph is a site's own service, not part of a node).
4. Run `./deploy.sh`. It creates the tokens, the login, the federation
   files and OpenMemory's collection, and starts everything.
5. Check DGX-B on its own: `bash tests/test-memory-backends.sh`,
   `python3 tests/agent_loop_test.py`, the dashboard at
   http://10.0.0.2:9200, and the vision model:
   `curl -s localhost:18002/routing/targets` lists
   `Qwen2.5-VL-7B-Instruct` at `http://vllm-server-vision:8005`.

## Turning federation on

On both DGX:

1. `maintenance/federation.sh init` (already done by deploy.sh), then
   `maintenance/federation.sh token` and give the value to the other DGX.
2. Register the other DGX, with **its** token:
   - on DGX-A: `maintenance/federation.sh peer dgx-b https://10.0.0.2:8402 <DGX-B token>`
   - on DGX-B: `maintenance/federation.sh peer dgx-a https://10.0.0.1:8402 <DGX-A token>`
   (after `tls init` and `tls trust` on both: "TLS between owners")
3. `maintenance/federation.sh enable`, plus each DGX's lines from the
   table in "Each DGX's own settings" (`place` on DGX-A, `lend` on DGX-B).
4. Restart vllm-proxy: `docker compose up -d --no-deps --force-recreate vllm-proxy`.
5. `curl -s localhost:18002/federation` lists the other DGX as `available`;
   on DGX-A, `/routing/targets` shows the vision model at `peer:dgx-b`.

Start one way (A → B: enable on both, but register a peer only on DGX-A),
then both ways. Once DGX-A places the vision model on DGX-B, vision
requests on DGX-A depend on DGX-B: while DGX-B is down they get a 503
`model_unavailable`. `maintenance/federation.sh place
Qwen2.5-VL-7B-Instruct local` and starting `vllm-server-vision` on DGX-A
undoes it, memory permitting.

## Testing

1. On DGX-A, Projects page: set the global slots to 1 for the test.
2. Send two requests at once, e.g. two dashboard Live Trace tests.
3. Expected: DGX-A's vllm-proxy log says `routing … to peer dgx-b`; DGX-B's
   Projects page shows the request under **federation**; both answers
   arrive.
4. Put the global slots back.

## Simulating it on one host

`tests/federation_sim/run.sh` starts two simulated DGX on an internal
Docker network with no published ports: this branch's vllm-proxy and a
fake vLLM (5 s per answer) each, 2 slots each, 1 lent. Nothing running is
touched, and it removes its containers and network when it ends.

```bash
docker build -t vllm-proxy-otp:fedtest vllm_proxy_otp   # not via compose: that would retag the live image
PY_IMAGE=mem0-backend:latest tests/federation_sim/run.sh
```

It checks: an idle DGX keeps its own request; 3 at once on A run 2 on A
and 1 on B, with B reporting its shared slot in use; 5 at once are all
answered while B never runs more than 1 of A's requests; a project at its
own slot limit sends its second request to B; with A's request
in B's shared slot, B's own agents still get the other slot (and the slot
A's request frees goes to B's waiting agent); a wrong token gets nothing.
B lends Qwen3-Coder-Next only, per model. With streamed requests (the fake
vLLM streams when asked): 3 at once run 2 on A and 1 on B, A never runs
more than its 2 slots, and its scheduler counts the streams while they
run. A burst of 6 inside one poll sends B exactly its 1 free slot. The
vision model placed on B: an idle A sends it there (streamed or not) and
its own vLLM never sees it; a model placed on a DGX that does not exist is
a 503, not an answer from A's model. The placement and B's vision share
are set the way the real DGX set them, in each side's `local.config`.


**Three DGX, set up as owners set up real ones** (`tests/federation_sim/run3.sh`,
2026-11-12): a chain A - B - C (A and C not paired), each with a fake vLLM,
this branch's vllm-proxy and a gate made from the real
`ui_gate/servers/federation-tls.conf.off` and nginx.conf maps.
`maintenance/federation.sh` itself makes each one's certificate, member
tokens, pinned peers and charter acceptance (in a sandbox per DGX), so the
scripts are tested with the code. Same isolation as above, on 10.231.77.0/24
(the 172.31.25x networks were taken by other projects' environments there).

```sh
docker build -t vllm-proxy-otp:fedtest vllm_proxy_otp
tests/federation_sim/run3.sh          # about 5 minutes
```

It checks: every link over TLS with a pinned certificate; the charter rule
on all three; reach over two hops with split horizon (A lends 2 slots, B and
C one each, so what B passes on can be told apart); overflow from B to a
peer; the gate's answers (right certificate and token 200, another member's
token 403, no certificate 400, an unpaired DGX 400, other paths 404); and
alerts: C silent, B raises peer_down (no charter alert), A hears nothing,
C back, B resolves it and C receives the encrypted alert B queued for it.
## Rolling back

`maintenance/federation.sh disable` and recreate vllm-proxy. Overflow
stops; a model placed on the other DGX then answers 503 until it is placed
back (`place <model> local`) and runs here again.

## Watching it

- `GET :8002/federation`: peers, status, their in-flight counts.
- `GET :8002/scheduler`: `federation.share_slots`, `in_use`, `available`.
- `/stats`: `federated_requests`, `federated_requests_received`,
  `federation_fallback_to_local`.
- Projects page: the **federation** row on each DGX.

## Keeping DGX-B up

DGX-B's models were stopped twice for ComfyUI and stayed down unnoticed:
6 days from 2026-10-12, 12 days from 2026-10-18. Every image request failed,
because the vision model is placed on DGX-B only. Now:

- **The mode says what DGX-B is for.** `maintenance/peer_mode.sh` with
  `status`, `comfyui` (stop the models, proxy first) or `fvllmp` (start
  them). It is kept on DGX-B in `~/.local/state/fvllmp/mode`; no file means
  `fvllmp`. Lend the memory to ComfyUI with `peer_mode.sh comfyui`, never a
  bare `docker stop`.
- **fedwatch** (every 15 min) reports DGX-B's stopped services and its mode,
  and warns when DGX-B runs older stack code than origin's main for what it
  runs (a `git pull` and rebuild there bring it level). In mode
  `fvllmp`, models stopped for 30 minutes are started again by
  `peer_mode.sh start` in the background (log
  `~/.local/state/fvllmp/peer_start-dgx-b.log`). In mode `comfyui` nothing
  is started. Nothing on DGX-A is ever restarted.
- **The vision test runs hourly** (`maintenance/vision.sh test`, token
  `PEARL_TEST_TOKEN` in `.env`): an invoice read through pearl, so
  "available" also means "able to read".
- **Alerts** go to the journal and to this node's alerts (the dashboard, then
  email and ntfy: "Alerts" below); no outside service.

- **Health per model** (`vllm_model_health`): each proxy checks `/health`
  of every model it serves itself every 5 s (down after 3 misses in a
  row, up at the first answer) and reports it in `/scheduler` as
  `model_health`. A model that is down lends no slots, so the other DGX's
  overflow skips it; a model placed on a peer where it is down gets a clear
  503 ("the model is down right now") instead of a failed upstream call;
  `/federation` lists each peer's models, and fedwatch reports "model X
  down on dgx-b". A peer from before this reports nothing and counts as
  healthy, as before.

**Starting DGX-B's models by hand** (what `peer_mode.sh start` does): one
at a time, each until healthy, because vLLM measures the free memory when
it starts and the three take about 0.93 of DGX-B's 121 GB:

| Order | Service | Needs free | Healthy after |
|---|---|---|---|
| 1 | vllm-embedder | ~20 GB | ~1 min |
| 2 | vllm-server-vision | ~12 GB | ~1 min |
| 3 | vllm-server (the coder) | ~88 GB | ~25 min (40 weight shards, ~22 s each) |
| 4 | vllm-proxy | — | seconds |

Use `docker start` (the containers keep their settings), not a bare
`docker compose up`. A `302` from DGX-B's `:8002/health` is the login gate
in front of the proxy (`ui_gate/servers/stack.conf`), not a fault: the
federation's own calls (`/v1/…`, `/scheduler`, with the federation token)
pass through it.

## Sharing between owners

The aim (user, 2026-10-31): other DGX owners join without money. A DGX lends
what it does not need and gets the same amount of work back when it needs
it. In four steps; **step 1 is in place: counting, nothing decides on it.**

1. **A ledger** (`vllm_federation_ledger`). Each request one DGX runs for
   another is credited on both sides: as *given* by the one that ran it, as
   *received* by the one that sent it (named by its `FEDERATION_NAME`, sent
   as `x-proxy-from`).
2. **Per-member tokens** (`vllm_federation_members`, `federation.sh member`):
   each member calls this DGX with a token of its own, so it is named by its
   token (the ledger trusts that, not `x-proxy-from`) and can be removed
   alone. In place, with **TLS between owners** below (2026-11-01).
3. Reciprocity in scheduling: a member that has given more is served first;
   one far in debt only from idle capacity. Nobody is cut off.
4. A short charter (what is processed, that nothing is kept, how to leave)
   and the first outside member.

**The unit is the work done for the requester, not GPU time** (a slower DGX
spends more of its own time for the same credits):

    credits = (prompt tokens * prompt + generated tokens * generated) * model weight

with the token counts vLLM reports in each answer, and one table on every DGX,
`federation_credit_weights` in `sys.config`. Calibrated 2026-10-31 on DGX-A's
coder with `maintenance/credit_calibrate.sh` (vLLM's own prefill and decode
times): 0.173 ms per prompt token, 22.86 ms per generated token, so
**prompt 1, generated 130**; vision 0.6 of a coder credit (provisional). The
times are per request and requests overlap on the GPU, so the ratio is an
upper bound; what matters is that every member counts the same way. Run the
script again after more use and adjust the table.

**Joining as a member** (two owners, A and B; each runs this on their own
DGX and passes one token to the other, by a channel they trust):

    # on A: B may send work to A
    maintenance/federation.sh member add dgx-b        # prints a token: give it to B
    # on B: A may send work to B
    maintenance/federation.sh member add dgx-a        # prints a token: give it to A
    # on A, with the token B gave:
    maintenance/federation.sh peer dgx-b https://<B's address>:8402 <token from B>
    # on B, with the token A gave:
    maintenance/federation.sh peer dgx-a https://<A's address>:8402 <token from A>
    # (certificates first: "TLS between owners" below)
    # each: FEDERATION_NAME=<its own name> in .env, then recreate vllm-proxy

A DGX keeps only the hash of each member's token (`members.config`) and the
gate a copy for its check (`ui_gate/federation-token-<name>.map`, mode 600).
`member remove <name>` ends that member alone; `member add` and `remove` take
effect without a restart. Once every peer uses its own token,
`federation.sh shared-token off` stops accepting the old single
`FEDERATION_TOKEN`. `GET :8002/federation` lists the members (names only).

**Reading it:**
- `GET :8002/federation/ledger`: per peer, credits and tokens given and
  received, the balance (given − received), the peer's own count of the same
  work from its last poll (`peer_counts`), and the `difference` (0 when both
  sides agree).
- `/metrics/prometheus`: `vllm_proxy_federation_credits_total{peer,direction}`.
- fedwatch checks every 15 min that both sides agree; a difference with the
  same peer in two runs in a row is reported (one run can catch a request
  still in flight).
- The counts survive restarts (`federation_ledger_file`, saved every minute).

**Reachable capacity** (2026-11-01, step 1 of the burst design in
docs/FEDERATION-DESIGN.md, 8.1; advisory, nothing decides on it yet):
- `/scheduler` → `federation.reachable`: per model, the free lendable slots
  reachable through this DGX by distance (`hops` 0 = its own), with the
  summed poll round trip (`rtt_ms`). The member asking is not told what was
  learned from it (split horizon); `federation_advert_hops` (3) distances.
- `GET :18002/federation` → `reach`: the same counted from here (a direct
  peer's own slots are hops 1); per peer `rtt_ms` and its `reachable`.

## TLS between owners

Decided 2026-11-01: the federation is a graph of independent DGXs with **no
central point**: no certificate authority, no VPN or hub everyone goes
through, no registry. Each link is an agreement between two owners, and each
DGX keeps its own list of whom it trusts. (WireGuard was considered and set
aside; a hub, or a CA held by one owner, would be exactly such a point.)

- Every DGX makes its own self-signed certificate once:
  `federation.sh tls init` (EC P-256, 10 years, `CN` = `FEDERATION_NAME`).
- Two owners who agree to federate hand each other the certificate file
  (`vllm_proxy_otp/federation/tls/node.crt`, public) and **compare the
  SHA-256 fingerprint over a second channel** (phone, in person), as with an
  SSH host key. Each then runs `tls trust <name> <their file>`.
- Calls between them go to the gate's **:8402** (TLS 1.3 only), never :8002:
  - the gate (`ui_gate/servers/federation-tls.conf.off`, enabled by `tls
    trust`) accepts a caller only with one of the certificates in
    `tls/peers/`, and only if its member token was issued to the same DGX
    (one member's token with another's certificate is a 403);
  - the caller (`vllm_federation_tls`) accepts the gate only if it shows
    exactly the certificate pinned for that peer (`cert` in peers.config,
    written by `peer` when the url is https and the certificate is trusted);
    hostnames are not checked: the pin is the identity, an address may change;
  - only `/v1/` and `/scheduler` pass;
  - :8002 no longer lets a peer through (2026-11-01): TLS is the only way in.
- Each DGX that is to be called needs :8402 reachable from its members (a
  public address or a forwarded port). A DGX that only borrows needs none.

Setting up a pair (A and B; each owner on their own DGX):

    # each, once
    maintenance/federation.sh tls init          # prints this DGX's fingerprint
    docker compose up -d --no-deps ui-gate      # once: mounts federation/tls
    # each, with the other's node.crt, after comparing fingerprints
    maintenance/federation.sh tls trust dgx-b /path/to/dgx-b.crt     # on A
    maintenance/federation.sh tls trust dgx-a /path/to/dgx-a.crt     # on B
    # each: the member token as before (member add), then the peer over TLS
    maintenance/federation.sh peer dgx-b https://<B's address>:8402 <token from B>   # on A
    maintenance/federation.sh peer dgx-a https://<A's address>:8402 <token from A>   # on B
    # each: recreate vllm-proxy; GET :8002/federation shows tls_pin per peer

`tls untrust <name>` ends the TLS link with that DGX alone (its pinned peer
is then not used, rather than reached without a pin); `tls list` prints the
fingerprints. A certificate cannot be revoked anywhere else, by design: each
owner removes it from their own DGX.

## Bursts: urgent signal and emergency reserve

Steps 2 and 3 of the burst design (docs/FEDERATION-DESIGN.md, 8.2 and
8.3; in place 2026-11-12, vllm_federation_burst).

- **The emergency reserve:** an owner sets slots per model lent only in
  answer to an urgent signal, for at most 15 minutes
  (`federation_burst_max_s`):
  `maintenance/federation.sh reserve Qwen3-Coder-Next 1` (0: none). None by
  default. While a grant runs, the scheduler lends share + granted slots,
  still keeping one slot local; the extra slots are offered to every member.
  Nothing is granted while this DGX's own requests wait.
- **The urgent signal:** a request that would wait here while no peer lends
  a free slot makes this DGX ask its peers, nearest (poll round trip) first,
  for 2 slots for 10 minutes (`federation_burst_ask`,
  `federation_burst_duration_s`), at most once a minute per model
  (`federation_burst_signal_every_s`): POST `/federation/burst` over the
  pinned link with its member token (the gate passes it on :8402). It polls
  at once after a grant, and the usual overflow does the rest.
- **Reading it:** `GET :18002/federation` → `burst`: the reserve, grants
  given (to whom, how many, seconds left), signals sent (and what came back).
- **Backfill:** a peer asked for more than its own reserve covers passes the
  signal on to its other peers (`federation_burst_hops`, 2: one step on;
  never back along the path). What they lend it, it lends on to the DGX
  that asked, and its own new work goes to them meanwhile (`burst` →
  `backfill_from`). C short, B without a reserve: A lends B 2, B lends C 2
  more, B's own work runs on A.
- Prompts never leave a direct pairing: C's run on B, B's on A; none of C's
  reach A.
- Tested on the three-DGX bench:
  - step 2: B flooded with 10 requests; its signal got 2 of 2 from C (A had
    no reserve then, granted nothing); C ran 3 of B's requests at once
    (share 1 + reserve 2);
  - backfill: A given a reserve of 2 (`federation.sh reserve`); C flooded
    with 12; C's signal got 2 of 2 from B, which has none of its own: A
    lent B 2, B lent C 2 more and ran 3 of C's at once, B's own requests
    ran on A meanwhile, and none of C's reached A.

## Alerts between DGXs

No outside service (decided 2026-11-01): DGXs pass alerts to each other
(vllm_federation_alerts), and every owner paired with the DGX concerned is
told: on the dashboard (Overview → Alerts, A2), by email through a mail
server on the node and by ntfy (A3).

**The owner's channels** (maintenance/alert_notify.py, every minute,
`fvllmp-alert-notify.timer`, as fvllmp): each incident once when it opens and
once when it is resolved.
- Email from `ALERT_EMAIL_FROM` to `ALERT_EMAIL_TO`
  (default the same mailbox), submission on 127.0.0.1:587 with the
  mailbox's password in `.env` as `ALERT_SMTP_PASSWORD`.
- ntfy, topic `fvllmp-alerts`: `maintenance/ntfy_setup.sh` (once, by the
  owner, in a terminal) makes ntfy's self-signed certificate, starts it,
  creates the owner's login and a publish-only user whose token goes to
  `.env` as `NTFY_TOKEN`, and prints what to enter in the phone app.
  A node without a public address: the owner forwards a port on a VPN
  server to the node's VPN address, port 2443, with MASQUERADE so that the
  answers go back over the VPN, not the node's default route. With the Android
  app, notifications arrive over its own connection to this server; the
  iOS app relies on Apple's push service relayed by ntfy.sh, which this
  server does not use (upstream disabled).
- A reboot of this DGX (the kernel's boot id changed) becomes an alert
  about it, resolved 30 minutes later.

**This DGX's own events:** fedwatch posts each PROBLEM / RESOLVED (its
Telegram delivery was removed); a site's network watcher posts a link it could not repair
(no carrier, uplink, tun0, tun1) and resolves it when the link is back.

- **Peers watch each other** (a DGX that is down cannot report itself):
  every 30 s each DGX looks at its peers; silent for 5 min
  (`alerts_peer_down_after_s`) → `peer_down`; a peer's model down for
  5 min → `peer_model_down:<model>`; no charter version in common while
  required → `charter_mismatch`. Resolved once when it is over.
- **Who is told:** the alert goes to this DGX's inbox, and is queued for the
  DGX concerned (its owner sees what was seen once it is back). Every other
  partner of that DGX sees the same on its own. An event about a DGX itself
  (POST `/alerts/local`, from that DGX only) goes to its inbox and to every
  peer.
- **The message:** encrypted for the receiving DGX (ECDH with its pinned
  certificate, AES-256-GCM) and signed by the sender's TLS key
  (vllm_alert_crypto); POST `/federation/alerts` with the member token,
  over :8402 (the gate passes only this POST). Not delivered: retried
  with back-off up to 72 h. Status only: never prompts or project content.
- **The inbox:** `GET :18002/federation/alerts` (incidents: one event seen
  by several DGXs is one incident), `POST /alerts/ack` (`{"keys": [...]}`
  or `{"all": true}`); kept across restarts (`/app/state`).
- A DGX's own event, e.g. from a script:
  `curl -s -X POST localhost:18002/alerts/local -d '{"type":"reboot","severity":"warning","text":"dgx-a rebooted","key":"reboot"}'`
  (`"state":"resolved"` with the same key closes it).

## The charter

Every owner accepts the federation charter (docs/charter/, based on the UDHR;
plan: docs/CHARTER-PLAN.md) before their DGX takes part. Step C2, in place:

    maintenance/federation.sh charter show            # the text, version and hash
    maintenance/federation.sh charter accept          # the OWNER, in a terminal: reads, types the
                                                      # first 8 characters of the hash, gives a name
    maintenance/federation.sh charter list            # here and at each peer: versions, common, ok
    maintenance/federation.sh charter require on      # no work to or from a DGX without a common version

- The acceptance is signed with the DGX's TLS key over the hash, node,
  time, certificate and owner's name; partners verify it with the
  certificate they pinned (vllm_charter_accept). Kept in
  `vllm_proxy_otp/federation/charter/` (gitignored): `accepted/<hash>.json`
  and a read-only copy of the accepted text under `<hash>/`.
- `/scheduler` publishes the records (`charter`); every forwarded request
  carries them (`x-fed-charter-acceptance`), so a member that only
  borrows is checked too.
- `require off` (default): everything is checked and shown, nothing
  refused. `require on`: overflow, sticky conversations and placed models
  skip a peer without a common version (a placed model answers 503 saying
  so); a member's request without one gets 403 `charter_mismatch`.
- A new charter version: owners accept it at their own pace; a DGX may
  accept several, and two DGXs work while they share one; `charter retire
  <hash>` ends an old one.
- Checking the work itself against the principles is steps C3-C5 (the
  guard model; not built yet).

## Known limits

- Each DGX polls the other's status every 5 s. Right after a busy moment it
  can still see the other as busy and queue locally: the safe side.

- A conversation's first offloaded turn starts without its cached prefix
  on the other DGX (slower first token). Its next turns stay there
  (`vllm_federation:sticky_peer/2`: same project and first user message)
  while that DGX lends a free slot and the model answers, for up to
  `federation_sticky_ttl_ms` (10 min) between turns, so the prefix is
  reused instead of bouncing between the two caches.
- An overflow request the peer answers with a 5xx runs here once (nothing
  reached the agent yet). A stream that breaks after it began is not
  retried: part of it reached the agent.
- `/metrics/prometheus` (fixed 2026-10-31; it answered 500): requests,
  federation counters, `vllm_proxy_peer_up` and `vllm_proxy_model_healthy`.
- The certificates are valid 10 years and nothing warns before they expire;
  a new one means `tls init` after removing `node.*`, and every owner
  trusting it again.
- Only two DGX so far; the code accepts more peers.

Host note (DGX-A, 11 Sep 2026): a firewall rule drops traffic to the first
address of a Docker network Docker numbers itself (172.23.0.2 then), so a
new network's first container is unreachable from the others. Another
service's netfilter container, crash-looping and rewriting rules, is the
likely cause. The simulation uses its own subnet and fixed addresses because of it.
