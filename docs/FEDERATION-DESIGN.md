# A federation of independent DGX Sparks: structure and algorithms

*Status: for discussion. Draft of 2026-11-01. Two machines run what is
marked "in place"; the rest is design, backed by a simulation.*

## 1. What it is for

Owners of NVIDIA DGX Spark machines lend each other GPU time. A machine that
has free capacity serves requests from others. When the owner needs more
than their own machine can give, they get the same amount back. Nothing is
bought or sold.

**Principles**, in order of priority:

1. **No central point.** No coordinator, registry, certificate authority,
   shared VPN or hub. The federation is a graph of independent machines; if
   any one of them disappears, the others keep working with each other.
2. **No money.** Contributions are counted in a hardware-independent unit
   and balanced over time, never paid for.
3. **Trust is pairwise.** Each link is an agreement between two owners. A
   machine works only with the machines its owner chose, and an owner can
   end one link without affecting any other.
4. **Local work comes first.** A machine lends only what its owner sets
   aside for lending, and always keeps capacity for its own users.
5. **Prompts stay within agreements.** A request is processed only by a
   machine the sender's owner paired with, unless a later design explicitly
   allows more and the owners agree to it (section 8.5).
6. **No externally controlled systems.** Everything runs on the owners'
   machines; no cloud service is required.

## 2. Terms

| Term | Meaning |
|---|---|
| **Node** | One DGX Spark running the stack: a model server (vLLM), a proxy in front of it, and a gate (the only port others may reach). |
| **Pairing** | An agreement between two owners. It is the only kind of link in the graph. |
| **Member** | A node allowed to send work to this node. A pairing usually makes each node a member of the other. |
| **Peer** | A node this node sends work to. |
| **Slot** | One request running at a time on a model. A node has a few per model. |
| **Share** | The slots per model a node lends (`federation_share`). At least one slot always stays local. |
| **Credit** | The unit of work done for someone else (section 7). |

## 3. Structure

```
   owner A ── pairing ── owner B ── pairing ── owner C
      │                                  │
   pairing                            pairing
      │                                  │
   owner D ─────────── pairing ─────── owner E
```

Every node keeps only its own view:

| Kept by each node | Contents |
|---|---|
| Own certificate | self-signed, made once; its fingerprint identifies the node |
| Trusted certificates | the certificates of the nodes its owner paired with |
| Members | for each member: its name and the SHA-256 of the token issued to it |
| Peers | for each peer: its address, the token that peer issued to this node, and the pinned certificate |
| Local settings | what it lends per model, which models it runs or places elsewhere |
| Ledger | per peer: work given and received, in credits and tokens |

There is no global list of nodes, no global balance and no shared state.

## 4. Joining and leaving

Two owners who want to pair:

1. Each node has made its certificate once (`tls init`).
2. The owners exchange certificate files over any channel, and **compare the
   SHA-256 fingerprints over a second channel** (phone, in person). This is
   the same idea as checking an SSH host key.
3. Each owner trusts the other's certificate (`tls trust <name> <file>`) and
   issues a member token for the other (`member add <name>`). Tokens go over
   a private channel.
4. Each sets the other as a peer: address, the token received, and the pinned
   certificate (`peer <name> https://<address>:8402 <token>`).

**Leaving** (`member remove`, `tls untrust`) is one owner's decision and ends
only that link. A certificate cannot be revoked anywhere else, by design.

**Reachability:** a node that lends must be reachable on one port (a public
address or a forwarded port). A node that only borrows needs no open port.

## 5. Security

**On the wire, in place:** mutual TLS 1.3 with **pinned self-signed
certificates**, with no certificate authority involved.

- The **gate** of the called node accepts a connection only if the client
  shows one of the certificates its owner trusted, and only if the member
  token in the request was issued to the same node. One member's token used
  with another member's certificate is refused. Only the inference paths
  (`/v1/…`) and the capacity endpoint (`/scheduler`) are reachable.
- The **caller** accepts the server only if it shows exactly the certificate
  pinned for that peer. Host names are not checked, so an owner may change
  address.
- The node's own users reach it on a different port, behind a login; peers
  cannot use that port.

**Tokens:** a node stores only the SHA-256 of each member token and compares
in constant time. The ledger names the sender by its token, not by anything
the sender claims about itself.

| Threat | What stops it |
|---|---|
| Someone on the network reads prompts | TLS 1.3 between nodes |
| A stranger calls a node | no trusted certificate: refused during the TLS handshake |
| A member's token is stolen | useless without that member's private key |
| A member impersonates another member | token and certificate must belong to the same member |
| A peer's address is taken over | the certificate pin does not match: refused |
| A member misbehaves | its owner's partners remove it; nobody else is affected |
| A node goes down | each peer marks it unreachable after 3 missed polls (15 s) and stops sending |

**Not addressed:** a paired node sees the prompts it processes. Trust between
owners is therefore part of the agreement (section 11, charter).

## 6. Sharing work (in place)

### 6.1 Capacity offers

Every node answers `/scheduler` with its free lendable slots per model, and
with whether each model it serves is healthy. A health check runs every 5 s,
and a model counts as down after 3 failed checks in a row. Each node polls its
peers every 5 s. A peer counts as unreachable after 3 missed polls in a row.

### 6.2 Deciding where a request runs

For each request, the proxy:

1. runs it **locally** if a local slot is free (local work comes first);
2. otherwise, **overflows** it to a peer that offers a free slot for that
   model and whose model is healthy. The peer with the lowest load wins.
   Between two polls the caller counts what it has already sent, so a burst
   never sends more than the free slots last reported;
3. otherwise, queues it locally.

**Other rules:**
- **Placed models:** a model a node does not run itself can be *placed* on a
  peer. Every request for it goes there, and the caller gets a clear error
  if that peer is down. A request that arrived from a peer is never sent on
  again, so two nodes cannot pass it back and forth.
- **Conversations stick:** the following turns of a conversation go to the
  same peer for up to 10 minutes, so its prompt cache is reused.
- **Fallback:** if the peer answers 5xx before anything was streamed, the
  request runs locally after all.

### 6.3 On the receiving side

Requests from peers run as a separate project with the lowest priority, and
use at most that model's share. Waiting local requests are admitted first.

## 7. Accounting (in place: counting only)

### 7.1 The unit

The unit is the work done for the requester, not GPU time, so that slower
and faster machines count the same work the same way:

```
credits = (prompt_tokens × w_prompt + generated_tokens × w_generated) × w_model
```

The token counts are the ones vLLM reports in each answer. The weights are
one table, the same on every node:

| Weight | Value | How it was set |
|---|---|---|
| w_prompt | 1 | from vLLM's own prefill and decode times on one machine: 0.173 ms per prompt token, 22.86 ms per generated token |
| w_generated | 130 | |
| w_model | 1 for the coding model; 0.6 for the 7B vision model (provisional) | relative cost of the model |

The ratio is an upper bound, because requests overlap on the GPU. What
matters is that every node counts the same way. The table should be agreed
between owners and versioned.

### 7.2 Two-sided ledger

Each request is counted on both sides: as *given* by the node that ran it,
and as *received* by the node that sent it. Each node publishes its own
counts per peer. A watchdog compares the two sides, and a difference that
persists across two runs in a row is reported. A single run can catch a
request that is still in flight.

There is **no global balance**: every balance is between two nodes.

### 7.3 Balances in scheduling (in place, 2026-11-21)

Only an **order**, never a refusal or a limit: when several DGXs' requests
wait for the slots this DGX lends, the one this DGX **owes most credits**
(what it received from that DGX less what it gave it, on their own two-sided
ledger) goes first; same balance, first come. A DGX in debt is still served,
from the same lent slots, after those it owes. Local work keeps its own
priority above all of them, as before.

- `vllm_scheduler:acquire/3` (a rank within the same priority) and
  `vllm_federation_ledger:rank/1`; for relayed requests, the balance with the
  partner that brought it.
- `federation_balance_priority` (true) switches it off.

## 8. Bursts: getting more capacity quickly (design)

**Problem:** a node suddenly needs more than its direct peers lend under
normal rules. The answer must not introduce a central point, and should keep
prompts within pairings.

**Agreed direction:**
- an **urgent signal**, plus an **emergency reserve** on each node;
- **backfill**;
- the **own region first**, then other clusters;
- a **configurable hop limit**.

### 8.1 Step 1: advertising reachable capacity (distance-vector)

Each node adds to its `/scheduler` answer what can be reached **through it**,
per model and per distance, much like a routing protocol:

```
reachable[model] = [ {hops: 0, slots: my own free lendable slots, rtt_ms: 0},
                     {hops: 1, slots: …, rtt_ms: …},
                     … up to H_adv − 1 ]
```

Node N computes this every poll, from the last answers of its peers:

```
for each peer Q (reachable, model healthy at Q):
    for each entry e in Q.reachable[model] with e.hops + 1 < H_adv:
        add {hops: e.hops + 1, slots: e.slots, rtt_ms: e.rtt_ms + rtt(N, Q)}
merge entries with the same hops: slots summed, rtt_ms = minimum
```

**Rules:**
- **Split horizon:** when N answers member P, it leaves out what it learned
  from P. N knows who is asking from the member token.
- **Aging:** a peer's entries are dropped when that peer becomes unreachable.
- **Only lendable capacity** is advertised (the share), never a node's
  reserved local slots.
- **Bounded size:** at most H_adv entries per model, whatever the network
  size.
- **Advisory only:** the slot counts can double-count capacity that is
  reachable over two paths, and they age by one poll (5 s) per hop. They
  only steer the search; the actual slots are granted by the lending node at
  request time.

The cost is no extra messages: the data rides on the 5 s poll a node already
makes.

### 8.2 Step 2: urgent signal and emergency reserve

- **Emergency reserve:** each owner sets an extra number of slots per model,
  `burst_share`, that may be lent only in response to an urgent signal, and
  only for a bounded time, for example 15 minutes.
- **Urgent signal:** a short message with an id, the model, the number of
  slots, the duration, the hop limit and the path so far.
- **Guided:** the signal goes only toward peers whose advertised reachable
  capacity (step 1) can help. The nearest are asked first, by measured
  latency.
- **Expanding:** if no guidance is available, the signal floods a small
  latency radius first (20 ms) and doubles the radius only while demand is
  unmet.
- **Loops and duplicates:** a node drops a signal whose id it has already
  seen, or whose path already contains it. The hop limit bounds the spread.

### 8.3 Step 3: backfill (prompts stay within pairings)

When the requester R's direct peer A has no free slot, A can still help: A
sends **its own** new work to its peers (B), and gives the slots that frees
to R. Every prompt crosses only one pairing that its owner agreed to:

```
R ──(R's work)──▶ A        A ──(A's own work)──▶ B
```

**Properties:**
- **Chains:** B can do the same toward C, up to the hop limit.
- **Timing:** new work moves at once, while running work finishes where it
  is. A freed slot is therefore available after the running request on it
  ends, roughly 10 s in our workload.
- **Ledger:** every link is counted on its own two-sided ledger. A gives to
  R and receives from B, so A comes out roughly even, B has lent and R has
  borrowed. No global accounting is needed.
- **Limit:** the extra capacity R can obtain is bounded by how much of their
  own work R's direct peers can move. More pairings raise this bound; more
  hops do not.

### 8.4 Regional priority

Pairings have a measured latency (the poll round trip). Lenders are taken in
order of path latency, so a node's own region is used before other clusters.
Distant clusters are reached over long pairings only when the region cannot
cover the demand.

### 8.5 Relay (proposed: [RELAY-DESIGN.md](RELAY-DESIGN.md))

In relay, a node further away serves R's requests *through* the path, so
R's prompts reach a node R never paired with. Relay meets more demand in
regional peaks. The proposal in [RELAY-DESIGN.md](RELAY-DESIGN.md):
- the request is sealed for the node that runs it, so the nodes in the
  middle never see the content;
- that node is known before sending: routes carry its relay card, signed by
  its node key and its owner key, naming its charter and consents;
- three separate owner opt-ins (send, relay, serve), all off by default;
- the same charter version on every node of the path, and a charter clause
  for relayed work;
- pairwise ledgers, counted from the server's signed receipt.

## 9. Simulation results

The simulation is a dashboard tab that runs in the browser. Its random
networks have these properties:
- owners pair with their nearest owners, and 25% of pairings are long-distance;
- each node has 2–4 slots per model and lends 1–2, with an emergency reserve of 1;
- latency is 5 ms plus distance, with about 150 ms across the map;
- each node that asks needs 4 extra slots.

All four designs run on the same network.

**Share of demand met with 1,000 nodes, hop limit 4:**

| Scenario | Today (1 hop) | Signal, direct peers | Signal + backfill | Relay |
|---|---|---|---|---|
| One node bursts | 100% | 100% | 100% | 100% |
| Global peak (10% of nodes ask, anywhere) | 62% | 69% | 88–93% | 92–99% |
| Regional peak (10% of nodes ask, neighbours) | 19% | 24% | 50% (4 pairings), 73% (8 pairings) | 98–100% |
| Nodes that saw prompts without a pairing | 0 | 0 | 0 | 80–340 |

**Hop limit sweep (regional peak, 1,000 nodes, 4 pairings each):**

| Hop limit | Backfill: demand met | Expanding search: messages per request | Guided search: messages | Relay: demand met |
|---|---|---|---|---|
| 1 | 24% | 11 | 1 | 24% |
| 2 | 49% | 48 | 5 | 64% |
| 3 | 50% | 70 | 5 | 87% |
| 4 | 50% | 109 | 5 | 98% |
| 8 | 50% | 690 | 5 | 100% |
| 20 | 50% | 1,324 | 5 | 100% |

**Reading:**
- With prompts kept within pairings, 2–3 hops already give all the gain
  backfill can give. Beyond that, more hops only add messages.
- Guided search keeps the message count flat (about 5 per request), whatever
  the hop limit or the network size; expanding search does not.
- In a regional peak the limit is structural: the neighbours are busy too,
  and backfill can only move as much work as the direct peers have. More
  pairings per node help (50% → 73%). Relay helps more, but only by sending
  prompts to hundreds of nodes the sender never agreed with.
- If one node bursts, its own region covers the demand within the first
  20 ms search stage, and the signal never leaves the region.

These are model results, and they depend on the stated assumptions. They
show trade-offs, not measurements.

## 10. Failure behaviour

| Event | Effect |
|---|---|
| A peer goes down | marked unreachable after 15 s; overflow stops; placed models answer with a clear error; nothing else changes |
| A peer's model goes down, but its proxy stays up | that model lends no slots; overflow skips it |
| The link breaks mid-stream | the stream fails; it is not retried, because part of it already reached the user |
| A peer answers 5xx before streaming | the request runs locally |
| A node is overloaded | queues locally; under step 2, sends an urgent signal |
| The two sides of a ledger disagree | reported if the difference persists across two checks |
| A certificate expires (after 10 years) | the links fail; re-pairing is needed. There is no expiry warning yet |

## 11. Open questions for discussion

1. **The charter:** what may be processed, that nothing is kept or logged
   beyond accounting, how to leave, how disputes are handled.
2. **The credit table:** who calibrates it, how changes are agreed and
   versioned, and how new models get a weight.
3. **Using balances:** should balances affect scheduling (step 4), and how,
   without ever cutting anyone off?
4. **The emergency reserve:** its size, its maximum duration, and whether
   reserve credits should count more.
5. **Hop limit:** our results suggest 2–3. Should it be per node or agreed
   network-wide?
6. **Relay:** proposed in [RELAY-DESIGN.md](RELAY-DESIGN.md), with
   three owner opt-ins and a charter clause; for the owners' decision.
7. **Discovery:** built 2026-11-21, opt-in: an owner may list their DGX
   (a contact and a region, signed with the owner key, in its relay card:
   `federation.sh relay list`, or the Owner page's Step 6); partners pass
   listed DGXs on, up to `federation_directory_hops` (3). Owners see "DGXs you
   could pair with" (owner, contact, region, charter, fingerprint). Nothing is
   trusted or paired by it: pairing stays the two owners' join. Unlisted DGXs
   are never passed on.
8. **Nodes behind NAT:** built 2026-11-21: a DGX behind NAT keeps a
   callback channel open to a partner its owner chooses
   (`federation.sh callback-to <partner> on`; the partner sets it as peer
   `callback://<name>`), over the same pinned TLS and member token. The
   partner reads its status from that channel instead of polling it, and
   hands it, on it, the requests it would have forwarded; they run there as
   the partner's (charter, lent slots, ledger), and the answers stream back
   (`vllm_callback`). Model requests only: alerts, burst signals and tasks to
   such a DGX do not travel this way. Tested in `tests/federation_sim/run_nat.sh`.
9. **Model diversity:** built 2026-11-21: model families in the shared
   credit table (`federation_model_families => #{<<"coder">> => #{models =>
   [...], credit_weight => W, substitute => false}}`). Credits: a model
   without its own weight takes its family's. Offers: with `substitute =>
   true`, a request no partner lends its own model for may go to a partner
   lending another model of the family (in the family's order), the request's
   model rewritten; off by default, since a different model answers
   differently.
10. **Certificate rotation:** built: changing a node's key (join.sh rotate,
    the Owner page's Step 5), accepted by each partner, no re-pairing. And
    (2026-11-21) a warning before a certificate expires (`vllm_cert_watch`):
    this DGX's own and each partner's pinned one, checked hourly; an alert
    under 90 days (`cert_warn_days`), critical under 14; in `/federation`
    ("certificates") and the L1 suite.

## 12. Roadmap

| Step | What | Status |
|---|---|---|
| — | Pairwise TLS with pinned certificates, member tokens, gate | in place |
| — | Overflow, placement, sticky conversations, health per model | in place |
| — | Two-sided ledger in credits, agreement check | in place (counting only) |
| 8.1 | Reachable capacity advertised in the poll | in place |
| 8.2 | Urgent signal and emergency reserve | in place (2026-11-12) |
| 8.3 | Backfill | in place (2026-11-12) |
| 7.3 | Balances in scheduling | in place (2026-11-21): an order among waiting DGXs, never a refusal |
| 11 | Charter, first outside owner | open |
| 8.5 | Relay ([RELAY-DESIGN.md](RELAY-DESIGN.md), R0–R5) | R0 agreed; R1–R5 built: cards, sealed format, forwarding, the sender's policy, small tasks (2026-11-21) |
