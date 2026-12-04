# FVLLMP Layer 1: what is implemented (2026-11-21)

**Layer 1 (L1)** is FVLLMP itself: the AI stack on each node, and the federation of nodes. Layers 0 (the machine), 2 (development teams) and 3 (component owners) are out of scope here (`docs/FEDERATION-DESIGN.md`).

**Status words used below:**
- **live:** running on the two pilot nodes, DGX-A and DGX-B.
- **tested:** built, and passing on the simulated benches (`tests/federation_sim`: 2, 3 and 4 nodes on one host). Not yet used between real nodes, because the pilot has only two.

---

## 1. The node: an AI stack its owner runs

| Capability | Status | Where |
|---|---|---|
| **Models** served by vLLM on the node's GPU: a coder (Qwen3-Coder-Next, NVFP4), a vision model (Qwen2.5-VL-7B), an embedder (nomic-embed-text), the charter guard (Qwen3Guard) | live | `docker-compose.yml`, `docs/DGX-B-MODELS-GUIDE.md` |
| **One endpoint for agents** (pearl-erl, :8500): tokens per agent, a semantic router; images go to the vision model | live | `pearl_erl/` |
| **The scheduler** (vllm-proxy): slots per model, priorities, a per-project slot limit, queueing, sticky conversations, a health check per model | live | `vllm_proxy_otp/` |
| **Agent memory:** facts (mem0), conversation turns (letta), documents (lightrag), an entity graph (graphiti on falkordb), code (codebase-memory), the proxy's own compaction summaries (trajrag); the memory proxy adds only related memory to a request | live | `hybrid_memory_proxy/`, `README.md` |
| **The gate** (ui-gate, nginx): a login in front of every web port; :8402 for partner nodes (pinned TLS); :9240 for the owner (HTTPS) | live | `ui_gate/` |
| **The dashboard** (:9200): status, projects and limits, live traces, memory views, federation, alerts, tasks, the owner | live | `stack_dashboard/` |
| **Watchdogs:** the network (netwatch), the gate, the partners (fedwatch), the L1 suite daily; alerts to the dashboard, the owner's mailbox and ntfy | live | `maintenance/*.timer` |
| **The L1 suite:** checks and measures the whole of L1 (42 checks on DGX-A) | live | `tests/l1/`, `docs/L1-SUITE.md` |

## 2. Joining: owners, keys and pairing

| Capability | Status | Where |
|---|---|---|
| **The owner key:** made in the owner's browser, kept on the node only encrypted with the owner's passphrase; it signs every owner act | live | `docs/OWNER-KEY.md`, `maintenance/owner.sh` |
| **The Owner page** (:9240, HTTPS), with steps: the owner key, the release, partners, the charter, the node's key, relay; messages and charter checks | live | `owner_agent_otp/` |
| **Pairing between two owners:** join cards; certificates confirmed by voice and pinned; member tokens encrypted for the other node. No certificate authority, no central list | live | `maintenance/join.sh`, `docs/FEDERATION.md` |
| **A node's key change,** accepted by each partner, with no re-pairing | live | `join.sh rotate`, Owner page Step 5 |
| **A warning before a certificate expires** (90 days; critical under 14), for the node's own certificate and each partner's | live | `vllm_cert_watch` |
| **The lab installer** for a new DGX Spark: models pinned by commit, images, configuration; upgrades in place | tested | `installer/`, `docs/LAB-NODE.md` |
| **Releases every node passes on:** source, installer and images, endorsed by owners with their keys, served at :8403. A newcomer downloads and verifies one, and the release carries the charter chain | live (both nodes serve `fvllmp-2026.11.21-b784b7f527`, endorsed by both owners) | `docs/RELEASE-SHARING.md`, `maintenance/release.sh` |

## 3. The charter

| Capability | Status | Where |
|---|---|---|
| **The charter**, founded on the UDHR: 12 principles, version 1 in force. Version 2 is a draft: P2 and P5 become absolute, and a new absolute P13 forbids interest-bearing debt and financial speculation | live (v1); draft (v2) | `docs/charter/` |
| **Signing is mandatory:** no node takes part unless its owner signed a version with the owner key. It applies to model requests, tasks, pairing and relays, and cannot be switched off | live | `vllm_charter_accept` |
| **Versions chain** without weakening: the core, the absolute points, can only grow | live | `docs/CHARTER-AMENDING.md`, `charter_chain.py` |
| **Refusals on model requests:** every new instruction is judged before it runs, by the node that runs it; refused in the client's format, naming the principle and point; a silent judge means refused | live (since 2026-11-21) | `vllm_charter` |
| **Refusals on tasks**, before acceptance, by purpose or likely direct effect: the declared purpose, every command, and inline scripts | live | `fed_tasks_charter`, `/charter/task` |
| **The judge** lists every matching point; an absolute point wins when one is listed | live | `docs/charter/JUDGE-SPECIFIC-RESULTS.md` |
| **Owner overrides** of a wrong refusal, signed with the owner key, counted and visible to partners; never for absolute points | live | Owner page, Charter checks |
| **Measured:** every harmful test request caught, none of the allowed refused; 0.27% wrong refusals on DGX-A's real work | — | `docs/charter/*RESULTS.md` |

## 4. Sharing work

| Capability | Status | Where |
|---|---|---|
| **Overflow lending:** a request that would wait here goes to a partner that lends a free slot for its model; the answer streams back | live | `vllm_federation` |
| **Model placement:** a model served on a partner is used there, or here when the partner is down | live | `model_registry` |
| **Model families:** credits per family; optionally, another model of the same family | tested | `docs/FEDERATION-DESIGN.md` §11.9 |
| **Urgent signal, emergency reserve and backfill:** a flooded node asks; its partners lend beyond their normal share | live | `vllm_federation_burst` |
| **Tasks for a partner:** a GA4GH TES subset; the owner's policy per partner and image (by digest) | live | `fed_tasks_otp/`, `docs/TASKS-DESIGN.md` |
| **The task sandbox:** no network unless allowed, read-only, capabilities dropped, limits on CPU, memory, processes and time; a GPU where allowed | live | `fed_tasks_run` |
| **Task data** content-addressed by SHA-256: range downloads, verified uploads, quotas, expiry, deletion | live | `fed_tasks_blobs` |

## 5. Accounting

| Capability | Status | Where |
|---|---|---|
| **A two-sided ledger in credits:** tokens (a generated token weighs 130 prompt tokens) times a model or family weight; tasks by CPU, memory and GPU seconds | live | `vllm_federation_ledger` |
| **Agreement check:** both sides publish their counts; a lasting difference is reported | live | fedwatch |
| **Balances in scheduling:** among waiting requests, the partners this node owes most go first. An order, never a refusal | live | `vllm_scheduler` |

## 6. Reaching further: relays, NAT, discovery

| Capability | Status | Where |
|---|---|---|
| **Relays:** a request reaches a node through partners; each owner consents (send, relay, serve) with their key. Sealed end to end (ECDH and AES-GCM): a relay sees who talks and the sizes, never the content. Receipts signed by the server | tested | `docs/RELAY-DESIGN.md` |
| **Multi-hop relays** along advertised routes (path vector) | tested | `run4.sh` |
| **Small tasks through relays** | tested | R5 |
| **Nodes behind NAT** serve their partner over a channel they keep open | tested | `vllm_callback`, `run_nat.sh` |
| **Discovery:** an owner may list their node (contact, region), signed. Listings travel in the nodes' cards up to 3 hops; no directory server. A listing introduces, never pairs | tested | `vllm_relay` |

## 7. Messages between nodes

| Capability | Status | Where |
|---|---|---|
| **Owner to owner:** sealed for the receiving node and signed by the sender; stored and forwarded for 72 h; receipts (queued, delivered, undelivered); replies; 64 KB; kept 80 days; not judged by the charter | live | `vllm_messages`, `docs/MESSAGES-DESIGN.md` |
| **Applications** send and read through the task runner, with their local token; each sees only its own | live | `fed_tasks_messages` |
| **A task's thread:** messages about a task, shown with it on both nodes | live | Tasks page |
| **The Owner page's inbox:** read, reply, compose | live | Owner page |
| **Through relays,** with their own consent (`fed-messages`) | tested | M2 |
| **Route search:** finds a node or an owner beyond the advertised routes, in rings of 2, 4 and 6 hops; only owners who consented to receive messages can be found | tested | `vllm_route_search`, `run_search.sh` |

## 8. Alerts between nodes

| Capability | Status | Where |
|---|---|---|
| **Partners watch each other:** a node silent, a model down, a charter mismatch, a certificate near expiry. Encrypted node to node, retried 72 h, grouped into incidents on the dashboard | live | `vllm_federation_alerts`, `docs/FEDERATION-DESIGN.md` |
| **No outside service:** no Telegram, no push provider; email through the owner's own mail server, and ntfy | live | `alert_notify.py` |

---

## Not yet

- **A third node.** Relays, NAT, discovery and route search have run only on simulated nodes.
- **Charter version 2:** the owners' and their lawyer's review, then each owner signs it.
- **Each node publishing its charter checker** (model, configuration, test results).
- **The dashboard's unread-message count.**
