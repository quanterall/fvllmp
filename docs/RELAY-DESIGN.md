# Relay: requests between DGXs that never paired (design, R0)

**Status:** R0 agreed (2026-11-21: inference first, hop limit 2; small
tasks only through relays). **R1–R5 are built:** cards and routes, the
sealed format, forwarding and serving, the sender's policy with pairwise
ledgers and the owners' switches (Owner tab, Step 6), and small tasks
(§12). Nothing is relayed unless the owners sign their consents, and the
serving owner sets a relay share (models) or accepts the sender in its task
policy (tasks).

**Defaults** (agreed 2026-11-21):
- inference first, tasks later (R5);
- at most one DGX in the middle (hop limit 2), configurable up to 3;
- three separate owner opt-ins (send, relay, serve), all off by default;
- a charter clause for relayed work (§9), reviewed by a lawyer before any
  relayed request runs.

## 1. Why

Today a request runs on this DGX or on a DGX its owner paired with. Burst
signals and backfill (§8.2, §8.3) stretch that, but every prompt still crosses
one pairing only. The simulation (§9 of the design) shows where that ends:

| Regional peak, 1,000 DGXs, 4 pairings | Demand met |
|---|---|
| Backfill (today) | 50% |
| Relay, hop limit 2 | 64% |
| Relay, hop limit 3 | 87% |
| Relay, hop limit 4 | 98% |

In a regional peak the neighbours are busy too. The capacity is further away,
and only relay reaches it.

The simulated relay sent prompts in clear text along the path: 80–340 DGXs
saw prompts without a pairing. In this design the DGXs in the middle see none
(§5); only the DGX that runs a request sees it, under its owner's consent and
the same charter (§4.3, §9).

Relay also answers two open questions of the design (§11):
- **Nodes behind NAT (Q8).** A DGX that cannot be called can still serve:
  its partner relays to it over the link the NAT'd DGX opened.
- **Discovery (Q7).** Owners see which DGXs are reachable and under which
  charter, before deciding to pair with any of them.

## 2. What must hold

1. **No central point.** Routes are learned from partners only, as today's
   reachable capacity is (§8.1). There is no registry, directory or relay
   service.
2. **The DGXs in the middle never see the content.** The request is sealed
   for the DGX that runs it; the answer is sealed for the DGX that sent it.
3. **The DGX that runs the request is known before it is sent.** Its owner,
   its certificate and the charter it accepted come with the route,
   signed by its node key and by its owner key.
4. **Every owner on the path consented,** and the others can check it.
5. **The same charter version** is accepted by every DGX on the path
   (operating rule 4, extended to the path).
6. **Accounting stays pairwise.** Each link keeps its own two-sided ledger;
   no global ledger.
7. **Local work first,** at every DGX on the path; relay is the last resort
   of the sender.
8. **Bounded:** hop limit, deadline, budget per partner, no loops.

## 3. Roles

```
 A ══════ B ══════ C          ══  a pairing (pinned TLS, :8402)
 sender   relay    server     A and C never paired
```

- **A, the sender:** a request it can neither run nor place with a partner
  (local, direct peers, burst and backfill all failed).
- **B, the relay:** a partner of both. Forwards bytes it cannot read.
- **C, the server:** runs the request, under its relay share.

One DGX may be all three for different requests.

## 4. Routes: a path vector with relay cards

Today each DGX adds to its `/scheduler` answer what it can reach through it:
slot counts per model and hop count (`vllm_federation_reach`). Counts are not
enough for relay: A must know **which** DGX it reaches, to seal for it and to
check its charter and consents. So the advert becomes a path vector (as in
BGP): each entry names its destination and the path to it.

### 4.1 The relay card

Each DGX that serves relayed requests publishes a card about itself:

```json
{
  "fvllmp_relay_card": 1,
  "node": "dgx-c",
  "cert": "<PEM of C's node certificate>",
  "cert_sha256": "…",
  "owner": { …C's owner binding, owner.json… },
  "charter": [ { …C's charter acceptance records, as in /scheduler… } ],
  "consent": {
    "send": ["model-a"], "relay": true, "serve": ["model-a", "model-b"],
    "at": "2026-12-01T09:12:00Z",
    "owner_sig": "…"
  },
  "issued_at": "2026-12-01T10:00:00Z",
  "expires_at": "2026-12-02T10:00:00Z",
  "node_sig": "…"
}
```

- `consent.owner_sig`: C's owner key over
  `fvllmp-relay-consent|node|cert_sha256|send|relay|serve|at`, with `send`
  and `serve` as sorted, comma-separated model names and `relay` as
  `yes`/`no` (`maintenance/federation.sh relay consent`; later the Owner tab).
  The consents are the owner's act. They change only when the owner changes
  them, or when the node's key changes (the consent names the certificate).
- `charter`: the node's charter acceptance records. Each is signed by the
  node key, and since the owner key exists, by the owner too; a new charter
  version needs no new relay consent, because accepting it is already the
  owner's signed act.
- `node_sig`: C's node key over
  `fvllmp-relay-card|node|cert_sha256|owner_sha256|charter hashes|consent owner_sig|issued_at|expires_at`
  (`-` for a missing owner or consent; the hashes sorted, comma-separated).
  Each part checks on its own; the node signature ties them together, so a
  relay cannot put an old consent or another binding into a card.
- **The card's id** is the SHA-256 of that message.
- **Expiry: 24 h.** The node re-signs its card hourly, with no owner act, and
  at once when its certificate, owner binding, consent or accepted charter
  versions change.
- **Checking a card:** the certificate matches `cert_sha256`, `node_sig`
  checks against it, the owner binding checks against the certificate (as
  `owner.sh verify`), every charter record checks against the certificate,
  and `consent.owner_sig` checks against the binding's owner key. A consent
  without an owner binding is refused.

### 4.2 The advert

In `/scheduler`, under `relay`:

```json
"relay": {
  "card": "<this DGX's card id>",
  "routes": {
    "model-a": [ {"to": "dgx-c", "card": "<C's card id>", "path": ["dgx-b"],
                  "path_cards": ["<B's card id>"], "slots": 2, "rtt_ms": 41} ]
  },
  "cards": { "<id>": { …card… } }
}
```

- A DGX lists a route to C only if **it pinned C** (a direct partner) or
  learned it from a partner and **its own owner consented to relay**.
- `path`: the DGXs between the receiver of this advert and `to`, nearest
  first. A route whose path contains the receiver is not sent to it (split
  horizon) and is dropped if it arrives (loops).
- `path_cards`: the card id of each relay on the path, so the receiver can
  check each relay's consent.
- `cards` carries only the cards the caller asked for: the poll asks with
  `/scheduler?relay_cards=<id>,<id>` for the ids it lacks (at most 32), so
  each card travels once. A DGX keeps only cards a partner named, each
  checked, until they expire.
- **Bounded:** at most `federation_relay_routes` (8) routes per model, the
  lowest `rtt_ms` first, and hops up to `federation_relay_hops` (2).
- **Advisory,** as `reachable` is: C decides at request time.

### 4.3 Which routes A accepts

A route is usable by A only if:
- the card checks (§4.1) and has not expired;
- C's card names **the same charter hash A accepted**, and so does the card
  of every DGX on the path (each relay publishes its own card, with
  `consent.relay`);
- C's card serves the model, and every relay's card says `relay: true`;
- no DGX on the path, nor C, is on A's owner's blocklist
  (`federation.sh relay block <node>`);
- A's owner consented to send that model through relays.

## 5. The sealed request

A generalisation of `vllm_alert_crypto` (already used for alerts between
DGXs), as a new module `vllm_relay_crypto`. It follows HPKE (RFC 9180) and
Oblivious HTTP (RFC 9458), with the keys the federation already has: each
DGX's node key (EC P-256) and the certificates in the cards.

### 5.1 The request

- A makes a fresh P-256 key pair; ECDH with C's certificate key; HKDF-SHA256
  with the label `fvllmp-relay-v1` gives the request key and a secret for the
  answer.
- The request body (the same JSON as a direct `/v1/chat/completions`) is
  encrypted with AES-256-GCM in **frames** of up to 64 KiB:
  - each frame's nonce is a base IV XOR the frame counter;
  - the associated data is the request id, `from`, `to`, the counter, and a
    "last frame" flag, so frames cannot be reordered, cut or moved to another
    request.
- The envelope header carries:
  - `v`, `id`, `from`, `to`;
  - the ephemeral public key;
  - the sha256 of A's own card (A's card travels with the first request to a
    given C);
  - A's node signature over all of these.
- C checks A's signature against A's card **before** decrypting anything, and
  checks A's card as A checked C's (§4.3): charter and consent included.

### 5.2 The answer

- The answer key comes from the request's shared secret and a fresh nonce of
  C's (as in OHTTP). Only A, who holds the ephemeral private key, can derive
  it.
- Server-sent events stream back as sealed frames, one or more events per
  frame, so tokens still reach the user as they are made.
- **The receipt** is the last frame. It is **not** encrypted, but signed by C:
  `{id, from, to, model, prompt_tokens, generated_tokens, credits, at}`.
  B checks it against C's certificate (pinned at B) before counting it;
  A checks it against C's card.

### 5.3 The exact formats (`vllm_relay_crypto`)

- **Header**, JSON: `v`, `id`, `from`, `to`, `deadline`, `card` (the sender's
  card id), `eph` (the ephemeral public key), `sig`. The sender's node key
  signs `fvllmp-relay-v1-request|id|from|to|deadline|card|eph`, so a relay
  cannot change where it goes, until when, or put its own key pair in. C
  refuses a header addressed to another DGX, then checks the signature
  before anything is decrypted.
- **Keys:** HKDF-SHA256, salt = the ephemeral public key, input = the ECDH
  secret; `request key`, `request iv` and `response secret`, each bound to
  `id|from|to`.
- **Frame on the wire:** `<<Len:32, Flag:8, CipherText, Tag:16>>`, at most
  64 KiB of plain text; `Flag` 1 marks the last frame. Nonce = IV XOR the
  frame counter; associated data = `fvllmp-relay-v1|req or resp|id|from|to|counter|flag`.
  The receiver counts frames itself, so a changed, reordered, dropped,
  repeated or moved frame does not open; a stream that ends before its
  last frame, or goes on after it, is an error.
- **Answer header:** `v`, `nonce` (32 random bytes). Answer key and IV:
  HKDF-SHA256, salt = the nonce, input = the response secret. A relay
  that answers in C's place cannot make frames that open.
- **Receipt**, JSON: `id`, `from`, `to`, `model`, `prompt_tokens`,
  `generated_tokens`, `credits`, `at`, `sig`; C's node key signs
  `fvllmp-relay-v1-receipt|` followed by those fields in that order, `|`-separated.
- **Not here:** the deadline and the id's freshness are checked by the
  relays and C in R3, on the signed header.

### 5.4 What B sees

B sees `from`, `to`, the sizes and timing of the frames, and the receipt
(model and token counts). It never sees the prompt or the answer.

C sees the content, as any DGX that runs a request does. That is why C's
owner, charter and consent are checked first (§4.3), and why the charter
clause (§9) is needed.

## 6. Forwarding

### 6.1 The gate

A new peer location on :8402: `location = /federation/relay`.
- Same rules as `/federation/burst`: a pinned client certificate and the
  member token of that DGX.
- `proxy_request_buffering off; proxy_buffering off;` so frames stream both
  ways.
- `client_max_body_size 16m` for inference; tasks (R5) get their own limit.

### 6.2 The request

`POST /federation/relay`, with the sealed frames as the body and these headers:

| Header | Meaning |
|---|---|
| `x-relay-id` | 128-bit random id, the same along the path |
| `x-relay-from` | A |
| `x-relay-to` | C |
| `x-relay-path` | the DGXs it has passed through, A first |
| `x-relay-hops-left` | decremented at each relay |
| `x-relay-deadline` | absolute time; past it, every DGX drops the request |

### 6.3 At a relay (B)

`vllm_federation_relay` (new) checks, and answers 4xx/5xx at once when any
check fails:
- its owner consented to relay;
- `to` is a direct partner of B, or a route B holds with hops left;
- the id has not been seen (an ETS table of ids until their deadline);
- B is not in `x-relay-path`;
- `hops-left` > 0, and the deadline has not passed;
- the partner it came from is within its budget:
  `federation_relay_budget` = {concurrent streams, MB per minute} per
  partner, as libp2p's circuit relay limits each relayed connection.

Then B appends itself to the path and streams the frames on over its kept-open
HTTP/2 connection to the next DGX (`vllm_peer_conn`), and the answer frames
back. B holds at most a frame in memory.

**Failure** is as today (§10 of the design): an error before the first answer
frame lets A try another route or queue locally; after it, the stream fails
and is not retried.

### 6.3a The body, both ways (R3)

A sequence of records `<<Kind:8, Len:32, Payload>>`:
- request: `h` the sealed header (JSON), `c` the sender's relay card, `f`
  one sealed frame each;
- answer: `h` the answer header, `f` sealed frames, `r` the receipt.

The answer's first sealed frame is `{"status", "content_type"}`: even the
HTTP status of the answer stays between sender and server. A relay passes
the records on as bytes; it never parses them.

### 6.4 At the server (C)

`vllm_federation_relay` opens the envelope (§5.1) and admits the request like a
partner's, as member `relay:<A>`:
- from `federation_relay_share` (slots per model, default 0, set by C's
  owner), separate from the share C lends its own partners;
- local work first, as always;
- only stateless requests: no memory, Pearl or sticky sessions over relay
  (their state lives on the sender's side);
- the charter check runs on the opened request, as for any request (shadow
  first, as the charter rollout did).

### 6.5 Built in R3

- `vllm_relay_forward`: `/federation/relay` (the gate's :8402, partners only),
  the relay's checks and budget (`federation_relay_streams` 4,
  `federation_relay_mb_per_min` 64 per partner), the server's checks, and
  `send/4` at the sender.
- **More than one relay** (2026-11-21), with `federation_relay_hops` above 2
  (the default stays 2): a relay passes a request for a DGX further away to
  the partner at the head of a route it knows (`vllm_relay:next_hop/3`): the
  nearest one whose relays all consented, with hops left for them, never back
  through the DGXs it came through. The ledger stays pairwise along the
  path: each relay counts "received" from the next DGX and "given" to the one
  before, from the server's receipt, checked against the server's
  certificate (pinned, or from its relay card). Tested in a 4-DGX chain
  (`tests/federation_sim/run4.sh`: A to D through B and C).
- `POST /relay/send?to=<dgx>&via=<partner>` with a chat body: this DGX only
  (never through :8402), for tests and owners. Its answer is the server's,
  with `x-relay-receipt` (the receipt checked) and `x-relay-complete`.
- `federation.sh relay share <model> <slots>`: the serving owner's slots for
  relayed requests (scheduled as `relay:<model>`, none by default, one slot
  always local).
- `/federation` → `relay` → `recent`: the last relayed requests seen here,
  as sender, relay or server, with receipts (never content).

## 7. At the sender (A)

The order for a request A cannot run at once:
1. local;
2. direct partners (overflow, placement);
3. burst signal and backfill;
4. **relay**: the usable routes (§4.3) for the model, lowest `rtt_ms` first.

Relay is skipped when:
- A's owner did not consent for that model;
- the request carries `x-fvllmp-no-relay: 1` (a user or an application that
  wants its prompts to stay within pairings);
- it is a memory, Pearl or sticky-session request.

### 7.1 Built in R4

- `vllm_handler`: a request that would wait here, with no partner lending
  a slot, relays only once the urgent signal for its model was **answered**
  without one (`vllm_federation_burst:tried/1`); while the signal is out it
  waits here. The route: the usable one with free slots and the lowest
  round trip (`vllm_relay:best_route/1`).
- The answer **streams to the client** as it arrives (`x-fvllmp-relayed: 1`);
  if nothing reached the client (a refusal, a relay down), the request runs
  here after all.
- **No retention:** a DGX running work for another DGX (a partner's request,
  or a relayed one) never stores a compaction summary of it
  (`vllm_compactor:no_retention/0`). Before R4, a partner's long
  conversations could leave summaries in the running DGX's memory.

## 8. Accounting

Each link counts on its own ledger, as backfill does:

| Ledger | Counts |
|---|---|
| A–B | A received from B; B gave to A |
| B–C | B received from C; C gave to B |

B comes out even; C has lent; A has borrowed. Nothing global is needed, and
the existing agreement check (each side publishes its counts) works unchanged.

Built in R4: C counts "given" to B when it answers; B counts "received"
from C and "given" to A, from the receipt as it passes, after checking it
against C's pinned certificate and the request's id; A counts "received"
from B from the receipt it checked against C's card. The 3-DGX bench checks
that each link's two sides agree.

The credits are C's, from C's signed receipt. B counts only a receipt that
checks against C's pinned certificate, so a relay can neither inflate nor
invent work.

## 9. Consent and the charter

### 9.1 The owners' three switches

Each is an owner act, signed with the owner key, from the Owner tab's Step 6
("Relay", built in R4: the switches signed in the browser, the relay share,
the blocklist, the routes and the last relayed requests) or
`federation.sh relay consent | share | block | unblock | off`:

| Switch | Meaning | Default |
|---|---|---|
| **send** (per model) | my overflow may run on DGXs I never paired with, under the same charter | off |
| **relay** (budget) | I pass sealed requests between my partners and DGXs they reach | off |
| **serve** (per model, slots) | I run sealed requests from DGXs I never paired with, under the same charter | off |

The switches go into the DGX's relay card (§4.1), so every DGX on a path can
check that the others consented. An owner can block a DGX
(`federation.sh relay block`); the block applies whether that DGX would send,
relay or serve.

### 9.2 A charter clause (draft for the lawyer)

A new charter version (v2, with `previous` = v1's hash), adding to "How the
federation itself operates":

> **Relayed work.** An owner may agree that work from machines it never
> paired with runs on its machine, that its own work runs on such machines,
> or that its machine passes such work between its partners. Each of these is
> a separate decision of the owner, recorded and signed. Relayed work is
> sealed for the machine that runs it; a machine that passes it on must not
> try to read, keep or alter it. The machine that runs it treats it as work
> from a partner: under this charter, and kept no longer than delivery. Work
> is relayed only between machines that accepted the same version of this
> charter.

- In `charter.json`, this is a new entry in `operating_rules`. It tightens and
  does not weaken the core, so `charter_chain.py` accepts the new version.
- Every owner accepts the new version from the Owner tab (Step 4, W3).
- Relay works only between DGXs that accepted it (§4.3).

## 10. Abuse and failure

| Threat | Answer |
|---|---|
| A relay reads or changes content | sealed and authenticated per frame (§5) |
| A relay drops or delays | A sees an error or a deadline, and tries another route |
| A relay inflates the ledger | only C's signed receipts count (§8) |
| A DGX floods through a relay | budget per partner (§6.3); the owner can block it |
| Loops, duplicates | path and id checks; hop limit; deadline |
| A forged route to a fake C | card signed by C's node and owner keys; a relay lists only partners it pinned or routes its owner consented to relay |
| A stolen node key | its card's owner signature is needed for consents; key change via Step 5 (W3) makes a new card |
| A DGX changes charter | its card names the new hash; routes through it drop at once |
| A replayed request | the id and deadline; C keeps ids until their deadline |

## 11. Phases

| Phase | What | Tests |
|---|---|---|
| **R0** | This document; the clause draft (§9.2); FEDERATION-DESIGN.md §8.5, §11 and the roadmap point here | the owners' and the lawyer's review |
| **R1** (built) | Relay cards (making, signing, checking: `vllm_relay_card` and `federation.sh relay card`); `routes` and `cards` in `/scheduler`, **shadow only**; a "Reachable DGXs" view on the dashboard | eunit; 3-DGX sandbox (A–B–C, A and C not paired; `tests/federation_sim/driver3.py`) |
| **R2** (built) | `vllm_relay_crypto`: sealed frames, the answer key, signed receipts | eunit with tampering: a reordered, cut, moved or forged frame, and a wrong key |
| **R3** (built) | `/federation/relay` in the gate and the proxy (§6): checks, budgets, streaming; admission at C | the sandbox: A's request runs on C; B's logs and memory hold no plaintext; every refusal case |
| **R4** (built) | The sender's policy (§7); ledger entries and receipt checks; the owner's three switches and blocklist (Owner tab step 6, `federation.sh relay`); the charter v2 offered for acceptance | L1 suite section H; the bench; a live test needs a third DGX (or a third proxy on B in a container) |
| **R5** (built) | Tasks (TES) over relay: A vouches for its applications, data by hash (the hash keeps it whole through relays), sealed | with Quanterall, later |

Each phase is its own PR, and nothing relays until R4 is deployed **and** the
owners have both turned the switches on and accepted charter v2.

## 12. Tasks over relay (R5)

Decided 2026-11-21: **small tasks only.** A DGX in the middle passes every
byte over its owner's line, so each relayed exchange (an upload, a download,
a submission) carries at most 256 MB (`federation_relay_task_max_mb`);
larger data moves only between paired DGXs. This fits computing where the
data already is.

- **Consent:** tasks are the service `fed-tasks` in the consents and routes:
  a sender's owner consents to send `fed-tasks`, a server's owner to serve it
  (the Owner tab's Step 6 shows a "tasks" row on a node with the task runner).
- **The sender's runner needs no change:** its proxy's `/fed-forward` lists
  the DGXs reachable through a relay for tasks (status `relayed`), and a call
  to one of them goes through the relay: the whole exchange (method, path,
  `content-type`, `range`, `x-fed-app`, the body) sealed for it
  (`vllm_relay_forward:send_task/5`).
- **At the server,** its proxy opens the task and hands it to its own task
  runner through the gate: a location on the stack network's host address
  (`ui_gate/servers/relay-tasks.conf`, port 18110), written by
  `federation.sh tls init` with a key only the proxy and the gate know
  (`relay-tasks.key`). The gate adds the runner's own key and says who sent
  it, as it does for a partner on :8402: `X-Fed-Member` the DGX that sealed
  it, `X-Fed-Relayed-Via` the partner that brought it. The runner's key never
  leaves the gate.
- **The server's owner decides node by node,** as for partners: the sender
  must be accepted in its task policy (Federation tasks tab: "Accept tasks
  from it", by name). The task's charter check, limits and accounting are the
  runner's, unchanged.
- **Receipts** for tasks count no credits yet (decision D5 in
  TASKS-DESIGN.md: task credits come later).

Tested in the 3-DGX bench (a stand-in for C's gate location and runner),
and the real gate location with nginx: refused without the key, the
sender's identity replaced by the one it derives.

## 13. Not in this design

- **Hiding the sender from C** (onion routing, as Tor does). C must know who
  sent the work to apply its charter and its consent; the federation is
  between known owners, not anonymous.
- **Automatic pairing.** Relay never pins anything; pairing stays a decision
  of two owners (join.sh / the Owner tab).
- **Relay of memory or Pearl sessions.**
