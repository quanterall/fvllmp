# Federation tasks: running other parties' work on federation nodes

Status: **design and plan, 2026-11-16.** Step T1 of the plan below.

The owner, 2026-11-16: "build a job route for running other parties' tasks on federation nodes. This was the goal: to have a real federation for task distribution."

The first intended user is a classification application for genetic labs, each lab's data on its own node. The design is general: any application, any federation node.

## 1. What a node offers

**A job route:** another party submits a **task** to a node:
- a container image named by digest;
- a command;
- inputs;
- the outputs it wants.

The node runs it under **its owner's policy** and returns the results. The interface is **GA4GH TES 1.1**, a subset, as Quanterall proposed:

| TES endpoint | Here |
|---|---|
| `GET  /ga4gh/tes/v1/service-info` | what this node accepts: images, limits, whether it takes work now |
| `POST /ga4gh/tes/v1/tasks` | create a task, which returns its id |
| `GET  /ga4gh/tes/v1/tasks/{id}` | state, logs (cut), outputs (by hash) |
| `GET  /ga4gh/tes/v1/tasks` | the caller's own tasks |
| `POST /ga4gh/tes/v1/tasks/{id}:cancel` | cancel |

**A data route:** content-addressed files, fetched and stored by SHA-256, resumable:

| | |
|---|---|
| `PUT  /fed/data/sha256/{hex}` | upload; refused unless the content hashes to `{hex}` |
| `GET  /fed/data/sha256/{hex}` | download, with HTTP range requests (resume) |
| `HEAD /fed/data/sha256/{hex}` | does this node hold it |

A task's inputs and outputs refer to these hashes. Small inputs may be inline (TES `content`).

## 2. Who may call: node-to-node trust

Changed on 2026-11-16, on the owner's decision. The first version gave each application its own certificate and token on every node it used. Instead:

- **An application talks only to its own node** (`127.0.0.1:18100`), with a token from that node's owner (`Authorization: Bearer`). It has no certificate, and never reaches another node itself.
- **Nodes trust nodes.** A node sends its applications' tasks to a peer with its existing federation identity: the pinned certificate and member token it uses for models. Its owner answers for what it sends; every owner has accepted the same charter. The application's name travels along as a label, for accounting and logs.
- **The transport is the proxy.** The task runner hands a peer-bound request to this host's proxy (`/fed-forward/<peer>/...`), which carries it over the kept-open, pinned HTTP/2 connection to the peer's gate. It is streamed both ways, because data runs to gigabytes. Only the proxy holds certificates and tokens. The runner proves itself to the proxy with **the node's task key**: a random key made by `install.sh`, of which the proxy keeps only the SHA-256.
- **On the receiving node, the gate** admits members (as for models) to the task routes. It tells the runner who is calling (`x-fed-member`, `x-fed-app` as the label) and adds the node's task key, so the runner can trust those headers. Anything else on the host can reach the runner's loopback port, but cannot claim to be a peer.
- **The owner** is the operator's login on the gate's owner port (`:9230`), which also adds the key. Guests, and loopback without the operator's login, are refused.

## 3. Where tasks run: the node runner

- **A service of its own,** `fed-tasks`: an OTP release (`fed_tasks_otp/`: cowboy, jiffy, one supervised process per task) on `127.0.0.1:18100`. It runs as the Linux user `fed-tasks`, with **its own rootless Docker**, set up like the CI runners (`ci-fvllmp`). It has no access to the host's Docker, the FVLLMP stack, or any other user's files.
- **Each task's container:**
  - `--network none` (the default; see decision D3);
  - read-only root, `--cap-drop ALL`, `no-new-privileges`, an unprivileged user;
  - limits on CPUs, memory, processes and disk;
  - a wall-clock limit, after which the task is killed and marked `SYSTEM_ERROR`;
  - only its own work directory mounted: inputs in `/work/in`, outputs from `/work/out`.
- **Outputs** are hashed into the data store and returned as hashes.
- **States** (TES): `QUEUED → INITIALIZING → RUNNING → COMPLETE | EXECUTOR_ERROR | SYSTEM_ERROR | CANCELED`. The state is kept on disk, so a restart loses no tasks; running ones are re-checked.
- **Architecture:** DGX Sparks are **arm64**. An image must be `linux/arm64`.

**Through a relay (2026-11-21, docs/RELAY-DESIGN.md §12):** a node can also
place small tasks (at most 256 MB an exchange) on a node it never paired
with, through a partner, sealed so the partner cannot read them. The
receiving owner accepts such a node by name in its policy, as any peer.

## 4. The owner's control

All in one file per node, `fed-tasks/policy.json`, edited from the dashboard's **Federation tasks** tab:
- **`local`, this node's applications.** For each: the image digests that may run **here**, whether it **may use peers** (`federate`), and its limits.
- **`peers`, the nodes that may send tasks here.** For each: `accept` (pause or allow, effective on the next request), the images it may run here, and its limits.
- **Limits:** concurrent tasks; run time, CPUs, memory and disk per task; the data quota; whether network is allowed (default no).
- **For the node:**
  - the total concurrent tasks;
  - **memory kept free for the models**: tasks wait rather than push the model servers out.

A node with no policy file takes no tasks: **off by default**.

**Where a task runs:**
- From a **peer:** here, or not at all; that node already chose this one.
- From a **local application:** here, when its image is on this node's list and there is room. Otherwise, if it may use peers, on a peer whose `service-info` says it accepts this node, has a free slot and allows the image. The runner copies the inputs the peer lacks, submits, mirrors the task's state here, and fetches the outputs back, verified. Otherwise it waits, trying peers again every 30 s.

## 5. The charter

The charter applies to federated work, tasks included. Each task carries a `name` and `description` (TES fields), which are **required here**.

**Refused before it is accepted (since 2026-11-21).** At submission, after the owner's policy accepts it, the runner sends `POST /charter/task` on this host's proxy a text for the charter's test, *its purpose, or its likely direct effect*:
- who sent it (this node's application, or a member node and its application);
- its name and declared purpose;
- what it would run: every executor's image, working directory and command;
- the scripts and data sent inline with it (TES inputs with `content`, cut at 6000 bytes each).

The proxy judges it as it judges a model request's instruction (`vllm_charter:check/4`): the same judge, the same 24-hour verdict cache, the same owner overrides, never for absolute points. Its answers:
- **allow**: the task is accepted;
- **refuse**: `403 {"error": "charter", "message", "check_id"}`; nothing is stored or run;
- **unavailable** (no answer within 30 s): `503 {"error": "charter_unavailable"}`. A member's task always fails closed; this node's own applications' tasks follow `charter_unavailable_local`. No answer from the proxy at all is also a refusal.

In shadow mode the proxy observes and allows. The check runs in the request's process, never in the scheduler, which must not wait.

**What it cannot see:** data fetched by hash (`sha256:` inputs), and what the image's own code does beyond the command. A task can still hide its effect there. What bounds it then is its sandbox (no network unless allowed, read-only, limits) and the owner's choice of images.

## 6. Accounting

- **Per application, on the receiving node:** CPU-seconds (the limit multiplied by wall time), memory GB-seconds (the limit multiplied by wall time), bytes in and out, and tasks by state. The application keeps its own side. Derived from the task records, so nothing can drift from what ran. `GET /fed/usage`: an application sees its own (through the gate); the node's owner, on the host, sees all.
- **Failed tasks:** a task that fails in its own code is charged, and so is one that runs past the node's time limit or that its application cancels. One this node loses (its own SYSTEM_ERROR, a restart) is not.
- **Credits** use the existing two-sided ledger with a task unit, so lending capacity for tasks and for models adds up in one place. The exchange rate between the two is decision D5.

## 7. Discovery

- `service-info` on each node tells **each caller its own terms**: whether it accepts that caller, the images it allows that caller, and room now (`free_slots`; `room_gb`, the memory free beyond what the node keeps for its models). The runner reads its peers' `service-info` when it places a task.
- Whether a node holds a piece of data: `HEAD /fed/data/sha256/{hex}`.
- No central registry: an application asks the nodes it knows, as with models.
- (Changed in T5: not through `/scheduler`. The task runner and the proxy stay separate, and `service-info` is the TES standard place for this.)

## 8. Plan

| Step | What | Ships |
|---|---|---|
| **T1** | this design | docs |
| **T2** | the node runner (Erlang/OTP): TES subset, policy, rootless Docker execution with limits, state on disk; tests with a fake Docker and a real one (arm64 `alpine` by digest) | `fed_tasks_otp/`, service user, systemd unit |
| **T3** | the gate: application identities (`federation.sh app add/remove/list`), `/ga4gh/tes/` and `/fed/data/` on :8402 for applications only | gate config, maps, federation.sh |
| **T4** | the data route: content-addressed store, range downloads, verified uploads, quotas | runner |
| **T5** | usage per application (`/fed/usage`), charter checks on tasks (`/charter/observe`; refusing before acceptance, `/charter/task`, since 2026-11-21), room in `service-info`; and guests on the inference port reach only the model API | runner, proxy, gate |
| **T6** | end to end: an application on DGX-A runs a reference task on DGX-B through the gate; identical results on A and B; hand the interface to Quanterall | test, docs |
| **T7** | node-to-node trust (section 2): local tokens, forwarding through the proxy, policy by local application and peer, the owner's Federation tasks tab | runner, proxy, gate, dashboard |

## 9. Decisions (the defaults these steps build on)

| | Question | Default |
|---|---|---|
| D1 | Interface | GA4GH TES 1.1 subset (section 1) |
| D2 | Who may submit | a node's own applications (local token); other nodes with their member identity (decided 2026-11-16: no per-application certificates) |
| D3 | Network inside tasks | **none**; per application only if the owner allows it |
| D4 | GPU for tasks | **built 2026-11-21, off by default**: a task asks with `resources.gpu: true` (an FVLLMP extension of TES); it runs only if its rules say `gpu: true` and the node allows `gpu_max_tasks` GPU tasks at once (0 by default); the container gets `--gpus all`, and the usage counts `gpu_seconds`. The GPU belongs to the models first: keep_free_gb still guards the shared memory. **Setup per node (sudo):** the NVIDIA container toolkit configured for the task runner's rootless Docker (`no-cgroups = true` in its config); without it a GPU task fails at start |
| D5 | Task credits versus model credits | **built 2026-11-21**: in the same two-sided ledger, as the model `fed-tasks`, weighed by the same credit table on every DGX: `federation_credit_weights => #{tasks => #{cpu_second => 1000, ram_gb_second => 50, gpu_second => 20000}}` (**provisional** rate: a core-second priced like a coder slot's work at about a twentieth of the machine; recalibrate from real use). The node that ran a partner's task counts "given", the sender "received" (both runners post to their own vllm-proxy, once per task). A relayed task's credits are not counted pairwise yet |
| D6 | Images | by digest only, from the owner's allow-list; the owner approves (pulls) them; no pulling at submit time |
