# Messages between nodes (design, 2026-11-21)

**Why:** nodes run each other's tasks and relay each other's work, but their owners and applications cannot say anything to each other through the federation. Questions like "your input is missing", "please resend with more memory" or "our node goes down for maintenance tonight" travel only outside it, by phone or email. Alerts are written by watchdogs, not people, go only to direct partners, and have no replies.

## Decisions (the owner, 2026-11-21)

1. **Who sends:** a node's owner, and the node's applications (the ones with a task token).
2. **Relays** carry messages only with a **separate consent**, as for models and tasks.
3. **The charter does not judge messages.** They are conversation, not work.
4. **Kept 80 days.**

## What a message is

| Field | |
|---|---|
| `id` | 32 hex characters, random |
| `from_node`, `from` | the sending node; `owner` or `app:<name>` |
| `to_node`, `to` | the receiving node; `owner` or `app:<name>` |
| `subject` | at most 200 characters |
| `body` | text, at most 64 KB; files go by the data route and are referenced by their hash |
| `task` | optional: `{origin_node, origin_id}`, the task as its sender knows it, so both nodes show the message with that task |
| `reply_to` | optional: the id of the message it answers |
| `at` | when it was written |

## Delivery

- **The same keys and machinery as alerts** (`vllm_alert_crypto`): each message is encrypted for the receiving node and signed by the sending one. It goes over the pinned-TLS link with the member token, to `POST /federation/messages`.
- **Store and forward:** not delivered means kept in the outbox and retried, with back-off, for 72 hours. Then it is marked undelivered.
- **Receipts:** the sender's copy shows queued, delivered (with the time) or undelivered.
- **Only partners whose owners signed the charter** take or send messages, as for all other work.
- **Through relays (M2):** a third relay service, `fed-messages`, beside models and tasks. A relay carries messages only when its owner consented to it. Messages are sealed end to end as relayed requests are: a relay sees which nodes talk and the sizes, never the text.

## Finding a route (M2b, built 2026-11-21)

Nodes advertise the routes they know within the relay hop limit. For a node beyond it, `vllm_route_search` asks, with the owner's decisions:
- **who can be found:** only owners who consented to receive messages through relays;
- **by what:** the node name, or the owner key's fingerprint, both unique;
- **how far:** at most 6 hops;
- **for what:** messages first.

How it works:
1. **Locally first:** a partner, an advertised route, or a route found earlier (kept 10 minutes).
2. **Then in rings of 2, 4 and 6 hops.** The asking node signs the request and carries its relay card. Each node that gets it, once per id:
   - checks the signature, the deadline, the path and a charter version in common, at most 60 requests an hour per asking node;
   - answers if it is the target, or knows a route to the target;
   - otherwise, if its owner consented to relay, passes it on, one hop less.
3. **The answer travels back** along the request's path. Each node on it learns "the target is through this neighbour" for 10 minutes, and adds its own card.
4. **The asking node checks every card** on the route before using it: the signatures, each relay's consent to relay, the target's consent to receive messages, and a charter version all of them accepted.

**Sending:** a message is then relayed hop by hop as usual, sealed end to end. A message to a node no route reaches starts a search before it is refused. The request carries only the node name or the owner fingerprint, never a message.

**Commands:** `GET /messages/find?node=<name>` or `?owner=<fingerprint>` (the owner's key), and `federation.sh message find`.

## Who may claim what (on the sending node)

- **The task runner** proves itself to the proxy with the node's task key. It may send only as `app:<name>`, for the application whose token called it.
- **The owner** sends through `federation.sh message` or the Owner page, which prove themselves with the owner's local API key. It lives in `~/.config/fvllmp/owner-api.key` (mode 600; the proxy holds only its SHA-256).
- Nothing else on the node can send, or read the messages.

## Reading

- **Owner:** `federation.sh message list`, the Owner page (M4) and the dashboard.
- **Applications:** through the task runner (M3), only the messages addressed to them, or about their own tasks.
- **A task's thread:** the messages whose `task` names it, shown in the task's details on both nodes (M3).

## Limits

- 60 messages an hour per sender.
- Inbox and outbox kept 80 days (`messages_keep_days`).

## Steps

| Step | What |
|---|---|
| **M1** | the proxy's message service: store, seal and sign, direct delivery with retries and receipts, retention; the owner's key and `federation.sh message send/list/show`; the gate location; tests and a bench phase |
| **M2** | relay service `fed-messages` with its own consent, sealed end to end (built 2026-11-21: the sender's owner consents to send it, the destination's to receive it, `federation.sh relay consent --send/--serve ...,fed-messages`; the relay carries it under its consent to relay) |
| **M3** | applications: send and read through the task runner; a task's thread in its details on both nodes (built 2026-11-21: `/fed/messages` on the runner, with the application's local token; `task` = one of its task ids, by default to the owner of the node that runs it; the Owner page's task details show the thread) |
| **M4** | the Owner page: inbox, compose, reply (built 2026-11-21: the Messages panel at the top of the Owner page, :9240; it refreshes every 30 s); the dashboard's count of unread messages: not yet |
