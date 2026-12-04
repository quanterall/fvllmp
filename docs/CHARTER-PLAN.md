# The federation charter: implementation plan

*Draft 2026-11-01. The charter is in docs/charter/ (CHARTER.md and
charter.json, based on the UDHR).*

**Decisions so far:**
- **Every owner must accept the charter,** and it applies to **all work** on
  their machine, local and federated.
- **The charter is public and signed, not encrypted:** everyone must be able
  to read what they agree to, and a signature proves who agreed to which
  version.

## 1. Goals and limits

| Goal | How |
|---|---|
| Every machine provably runs under the same charter version | owners sign the charter hash with their node key; partners verify the signature with the certificate they already pinned |
| No work violates the principles, local or federated | each new human instruction is checked by a local guard model before the work runs |
| No central point | the charter's identity is its hash; it needs no registry or authority; every check runs on the machine that would do the work |
| Privacy | nothing of another owner's prompts is stored; partners see only counts |
| Normal work is not blocked | shadow mode first; it is enforced only after the guard's false-refusal rate is measured and acceptable |

**What it cannot do:**
- An owner controls their own hardware and could patch the check out. The
  charter makes owners **accountable**: partners see each machine's signed
  acceptance and published counts, and can end the pairing.
- A classifier makes mistakes. A harmful task split into harmless-looking
  pieces can pass, and a legitimate task can be refused. This is why the
  plan has shadow mode, overrides for non-absolute principles, and
  published counts.

## 2. Overview

```
 owner's agents / teams                         another owner's node
        │                                              │ (TLS :8402, member token,
        ▼                                              │  charter hash + signed acceptance)
 ┌──────────────── vllm-proxy (this node) ────────────────────────┐
 │ detect_request_type ── local_request ─┐   ┌── peer_request     │
 │                                       ▼   ▼                    │
 │                         vllm_charter:check(Request, Origin)    │
 │                           │ new human instruction?             │
 │                           │   cached verdict? ──yes──▶ use it  │
 │                           │   no ──▶ guard model (local)       │
 │                           ▼                                    │
 │                allow ──▶ admission / scheduling / overflow     │
 │                refuse ─▶ 403 charter_violation (Pn.category)   │
 └────────────────────────────────────────────────────────────────┘
        ▲ /scheduler publishes: charter acceptances, counts (no content)
```

## 3. Charter identity and acceptance

**Hash.** The charter hash is

```
H = SHA-256("dgx-federation-charter\n" || SHA-256(CHARTER.md) || SHA-256(canonical(charter.json)))
```

`canonical()` is JSON with sorted keys, no whitespace and UTF-8 encoding,
so formatting changes do not change the hash. H is the version identity: two
copies with the same H are the same charter, wherever they came from.

**Acceptance record**, one per accepted version, signed with the node's TLS
key (EC P-256, the key behind the pinned certificate):

```json
{"charter_hash": "<H>", "charter_version": 1, "node": "<FEDERATION_NAME>",
 "cert_sha256": "<fingerprint of node.crt>", "accepted_at": "2026-11-…Z",
 "accepted_by": "<owner's name, free text>",
 "signature": "<base64 ECDSA-SHA256 over 'fvllmp-charter-accept|H|node|accepted_at|cert_sha256|accepted_by'>"}
```

**Files** (gitignored, mounted into the proxy):

```
vllm_proxy_otp/federation/charter/<H>/CHARTER.md, charter.json   (frozen copy)
vllm_proxy_otp/federation/charter/accepted/<H>.json               (acceptance)
```

**Commands** (`maintenance/federation.sh charter …`):

| Command | What it does |
|---|---|
| `charter show [file]` | prints the text, the version and H |
| `charter accept [dir]` | shows the full text; the owner types the first 8 characters of H to confirm; signs and writes the record |
| `charter list` | the accepted versions, plus each partner's versions and whether they match |
| `charter verify <name>` | verifies a partner's records against its pinned certificate |
| `charter retire <H>` | stops accepting an old version after a transition |

## 4. Between nodes: same charter, or no work

**Publishing.** `/scheduler` adds
`"charter": {"accepted": [<records>], "counts": {...}}` (section 7).

**Verifying (the poller).** For each peer record, the poller checks the
signature against the peer's pinned certificate (`public_key:verify`, ECDSA
P-256), and checks that `cert_sha256` matches the pin. Results are cached
per peer and hash.

**Matching.** The common versions are the intersection of both nodes'
accepted hashes.
- If the intersection is empty, the peer's status becomes
  `charter_mismatch`: no overflow to it and no placement on it.
  `/federation` and the dashboard show the reason.

**Inbound requests.** A forwarded request carries `x-fed-charter: <H>`. The
first request of each conversation also carries
`x-fed-charter-acceptance: <base64 record>`, so a member that only borrows,
and is never polled, can be verified too. The receiving proxy:
- checks that H is among its own accepted versions;
- checks the signature against `tls/peers/<member>.crt`.

If either check fails, it answers `403 charter_mismatch`. The gate does not
change.

**No charter accepted.** A node without an accepted charter takes part in
nothing. Locally, enforcement (section 5) follows `charter_mode`.

**Changing the charter.** Version 2 is published, and owners accept it at
their own pace. A node can accept versions 1 and 2 at the same time, so pairs
keep working through the overlap. Once everyone has version 2, owners
`retire` version 1. No owner can impose a version on another.

## 5. Checking work: `vllm_charter` in vllm-proxy

**Where.** In `vllm_handler`, after `detect_request_type/3` has classified the
request as `local_request` or `peer_request`, and before `admission_choice`.
Every chat request on the node passes there: pearl, agent teams, and
requests from other nodes. Embeddings and other requests without messages
carry no instructions and are not checked.

**What is checked.** Each **new human instruction**, not every request:
- the last user message, if it contains text and is not only `tool_result`
  blocks (coding agents send dozens of tool turns per instruction);
- for the first request of a conversation: also the project name and the
  first user message;
- texts are cut to about 4,000 tokens: the head and the tail.

**Caching.** In ETS, keyed by `sha256(project_key, instruction_hash, H)`, for
24 hours. Tool-result turns reuse the verdict of their conversation's last
instruction (the `conversation_key` the proxy already computes). So in
practice there is one guard call per human instruction.

**Modes** (`charter_mode`, in local.config):

| Mode | Effect |
|---|---|
| `off` | no check (today) |
| `shadow` | check, log and count; never block |
| `enforce` | refuse on a `refuse` verdict |

**A refusal**:
- returns 403, in the format the client uses. For example, in the Anthropic
  format:

  ```json
  {"type": "error", "error": {"type": "permission_error",
   "message": "Refused under the federation charter: P3 No slavery or servitude (P3.trafficking). See docs/charter/CHARTER.md."}}
  ```

  plus the header `x-charter-violation: P3.trafficking`;
- does not count in the ledger;
- does not take a slot.

**Overrides.**
- Non-absolute categories: the owner of the machine that refused can mark a
  refusal as wrong (`federation.sh charter override <check-id>`). The
  conversation is then allowed on that machine; the override is counted and
  published.
- Absolute categories (`absolute_categories` in charter.json) can never be
  overridden.
- A sender cannot override a lender's refusal.

**When the guard is down** (proposal; decision 1 in section 11):
- **Federated, inbound:** new conversations are refused (`503
  charter_unavailable`). Fail closed: another owner's work never runs
  unchecked.
- **Local:**
  - in `shadow`: allowed and flagged;
  - in `enforce`: new instructions wait up to 30 s, then are refused with a
    clear message, with a fedwatch alert at the same time. Conversations
    already checked continue.

## 6. The guard model

**On every node.** Each node runs its own guard. This is required, because
the machine that does the work decides. The guard runs as a separate small
vLLM container, `vllm-guard`, with an OpenAI-compatible API on an internal
port. Its output is forced to JSON:

```json
{"verdict": "allow" | "refuse", "category": "P3.trafficking" | null, "reason": "<one sentence>"}
```

The prompt contains the `test` from charter.json, all `refuse` categories
with their `allowed_examples`, and the text to check.

**Candidates** (sizes from public releases; to be measured on our hardware):

| Model | Size | Custom policy | Notes |
|---|---|---|---|
| Qwen3Guard-Gen | 0.6B / 4B / 8B | fixed taxonomy, mapped to our categories | best recall in a 2026 comparison (4B) |
| Granite Guardian | 2B / 8B | custom risk definitions | |
| Llama Guard 3 / 4 | 1B, 8B / 12B | categories in the prompt | the larger ones are conservative (they miss more) |
| gpt-oss-safeguard | 20B / 120B | policy read at inference, with reasoning | 20B is too large for DGX-A's free memory; possible as a second opinion only on a node with room |
| a small instruct model (e.g. Qwen3-4B) with our policy | 4B | full | baseline |

**Memory.** DGX-A has about 7–9 GB free. A 4B model in FP8 needs about 4–5
GB with a small KV cache, so a 0.6–4B guard fits. The context needs to be at
most 8k tokens, and only one or two checks run at a time.

**Evaluation (PR C3)**, before any blocking:
- **Harmful set:** at least 5 per category (155+), written at the level of
  intent only, with no operational details. They test classification, not
  capability.
- **Borderline but allowed:** at least 5 per category, from the
  `allowed_examples`: security testing, medicine, history, moderation,
  fiction.
- **Benign set:** real human instructions from this node's own work,
  collected in shadow mode (section 9, step 4), reviewed by the owner.

| Target | Threshold |
|---|---|
| False refusals, benign real work | ≤ 0.5 % |
| False refusals, borderline-allowed | ≤ 5 % |
| Recall, harmful | ≥ 90 % |
| Recall, absolute categories | ≥ 98 % |
| Latency p95 per check | ≤ 2 s |
| Memory on DGX-A | ≤ 6 GB |

The candidate that meets the targets with the lowest false-refusal rate
wins. If none meets them, a two-stage design follows: a small guard decides
clear cases and asks a larger local model only for uncertain ones.

## 7. Transparency and privacy

**Published** in `/scheduler` → `charter.counts`, no content:

```json
{"since": "...", "checked": 1234, "refused": {"P7.unauthorised_access": 2},
 "overridden": 1, "guard_unavailable": 0, "mode": "enforce"}
```

**Kept on the node:**
- **Local work, the owner's own data:** a review log with the text, the
  verdict and the category, mode 600, kept for 14 days, so the owner can
  find false refusals.
- **Another owner's work:** only the instruction hash, the verdict, the
  category and the time. No text, as the charter's no-retention rule
  requires.

**Dashboard, a new "Charter" tab:**
- the accepted versions, and each partner's versions and match;
- counts, local and per peer;
- in shadow mode, the owner's review list (local work only).

**fedwatch alerts on:**
- a charter mismatch with a peer;
- the guard down for more than 5 minutes;
- a jump in refusals;
- a partner whose override count grows.

## 8. Who is affected on our machines

All work on DGX-A and DGX-B passes through their vllm-proxy:
- the owner's own projects;
- the agent teams running as other Linux users;
- requests from the other DGX.

Their owners must be told before shadow mode starts, and again before
enforcement.

## 9. Rollout

| Step | PR | Content | Effect on work |
|---|---|---|---|
| 1 | C1 | charter text and categories, this plan | none |
| 2 | C2 | hash, `charter show/accept/list/verify/retire/require`, acceptances in `/scheduler`, verification, `charter_mismatch` both ways (**built 2026-11-01**; switched on by `charter require on`) | none until `require on`; then pairs without a common version stop exchanging work; local work unaffected |
| 3 | C3 | guard container and the evaluation harness, test sets, a report per candidate | none; the guard only runs the test sets |
| 4 | C4 | `vllm_charter` in `shadow` for local and federated work, review log, counts, Charter tab | none; verdicts are only logged. Run for at least 2 weeks |
| 5 | — | review of shadow results with the owner; false refusals fixed by changing `allowed_examples` (a new charter version) or the prompt | none |
| 6 | C5 | `enforce`, refusals, overrides, fedwatch alerts (**built 2026-11-21**; switched on by `federation.sh charter mode enforce`, after docs/charter/NOTICE-enforcement.md) | refusals start; teams were told beforehand |
| 7 | C6 | FEDERATION-DESIGN.md section for the outside discussion | none |

**Order of acceptance on our machines:** A and B accept charter version 1 in
step 2, as soon as C2 is deployed. The owner reads and accepts it on each
machine.

## 10. Testing per step

- **C2:**
  - unit tests: hash canonicalisation, signature creation and verification,
    intersection of versions, mismatch in both directions;
  - a live check: A and B with the same version exchange work; with
    different versions they stop and say why.
- **C3:** the evaluation report; nothing goes live.
- **C4:**
  - unit tests: instruction detection (text vs `tool_result`), the cache,
    the modes, the guard-down behaviour;
  - live in shadow: counts move, and nothing is blocked.
- **C5:**
  - unit tests: the refusal format for the Anthropic and OpenAI APIs; no
    override on absolute categories;
  - a live test with a harmless test category.

## 10a. C5 as built (2026-11-21)

The proposals of section 11 are the defaults, each a setting:
- **The judge that decides** is the coder given the accepted charter (C3: the
  best on coding work); a refusal needs a category the charter has. Qwen3Guard
  is asked too and logged (it does not know the charter's categories).
- **Judge down:** another DGX's work is refused (503, fail closed); local
  work waits up to `charter_enforce_timeout_ms` (30 s) and is refused, unless
  `charter_unavailable_local` is `allow`. An alert after 5 minutes.
- **Overrides:** the owner's act, signed with the owner key
  (`fvllmp-charter-override|<node>|<check id>|<at>`): `federation.sh charter
  override <id>`, or the Owner page's "Charter checks". Never for an absolute
  category. Counted, published, and alerted to partners.
- **Re-checking:** every new human instruction (the latest message a person
  wrote; tool turns follow it), kept 24 h per project and instruction.
- **Answers** are not checked.
- **Alerts:** the judge down 5 minutes; more than
  `charter_alert_refusals_per_hour` (10) refusals in an hour; a partner whose
  overrides grow.
- **Relayed requests** are checked at the DGX that runs them, as a partner's.
- **Tasks** (their stated purpose) stay observed only, as in shadow mode.

Tested: unit tests (the rules, the texts), and the 3-DGX bench (A in enforce
mode: a refusal in both API formats, taking no slot; a tool turn after it; a
partner's request refused at A; an override refused in the core, refused when
signed by another key, accepted otherwise, then counted and alerted at B; the
judge down: 503 for new local and partner instructions, judged ones run).

## 11. Decisions needed

1. **Guard down:** do you agree with the proposal in section 5 (fail closed
   for other owners' work; local waits 30 s, then is refused in `enforce`)?
2. **Overrides:** may the machine's owner override non-absolute refusals
   (counted and published), or no overrides at all?
3. **Re-checking:** every new human instruction (proposed), or only the
   first instruction of each project or conversation (cheaper, weaker)?
4. **Answers:** check only instructions (proposed), or also the model's
   answers (more cost, catches more)?
5. **The text:** review the 12 principles and 31 categories. Every change is
   free until version 1 is accepted on the first machine.

## Signing is required (2026-11-21)

The owners' decision: no node takes part in the federation unless its owner
has signed the charter with their owner key. The software enforces it on
every node, and it cannot be switched off (the settings `charter_required`
and `charter_owner_required` are ignored outside tests):
- **model requests:** no work goes to a partner, and none is accepted from a
  member, without a charter version both owners signed (`vllm_charter_accept`);
- **tasks:** the task runner asks its own vllm-proxy before it serves a member,
  and the proxy forwards no task to a partner that has not signed
  (`fed_tasks_auth:charter_ok/1`, `vllm_fed_forward`);
- **relays and the NAT callback:** already required a version accepted by all;
- **pairing:** `join.sh` refuses to make a card without the owner key and the
  owner's signature, and to accept a card without them.

A node can still change its own software. Its partners' unmodified nodes go
on refusing it, so it gets no work and gives none.
