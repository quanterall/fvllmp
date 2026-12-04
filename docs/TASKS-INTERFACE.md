# Federation tasks: the interface for applications

How a program on an FVLLMP node (an **application**, e.g. a lab's classifier) runs work through the federation. The design and its reasons are in `docs/TASKS-DESIGN.md`. A complete working client is `fed_tasks_otp/examples/tes_client.escript` (Erlang/OTP 27, OTP libraries only).

## 1. The one rule: talk to your own node

An application talks **only to the FVLLMP node it runs on**, at `http://127.0.0.1:18100`, with a **token** from that node's owner:

```
Authorization: Bearer <64 hex>
```

The owner creates the application and its token on the dashboard's **Federation tasks** tab; the token is shown once. The owner can replace or remove it there at any time.

There are no certificates, no fingerprints and no addresses of other nodes to manage. Whether a task runs **on your node or on a peer** is your node's decision, made by its owner's policy:
- it runs here when your image is on this node's list for you and there is room;
- otherwise, if your application **may use peers**, your node sends it to a peer that accepts this node's tasks and has room. It goes with your node's own federation identity, the same one as for models.

Either way you see the same task on your own node, and you download its results from your own node.

## 2. Tasks: GA4GH TES 1.1 (subset)

| | |
|---|---|
| `GET  /ga4gh/tes/v1/service-info` | what this node lets you do, and room now (section 4) |
| `POST /ga4gh/tes/v1/tasks` | create; answers `{"id": "<uuid>"}` |
| `GET  /ga4gh/tes/v1/tasks/{id}?view=MINIMAL\|BASIC\|FULL` | state; with FULL, logs and outputs |
| `GET  /ga4gh/tes/v1/tasks?view=...` | your tasks (only yours) |
| `POST /ga4gh/tes/v1/tasks/{id}:cancel` | cancel (also on a peer, if it went there) |

A task:

```json
{
  "name": "classify sample S-0142",
  "description": "classify the viral reads of one sample against the reference panel",
  "inputs":  [{"path": "/work/in/reads.fq",  "url": "sha256:<hex>"},
              {"path": "/work/in/params.json", "content": "{\"k\": 31}"}],
  "outputs": [{"path": "/work/out/report.json"}],
  "resources": {"cpu_cores": 4, "ram_gb": 8, "disk_gb": 20},
  "executors": [{"image": "registry.example/labapp-classify@sha256:<64 hex>",
                 "command": ["classify", "--in", "/work/in", "--out", "/work/out"],
                 "workdir": "/work",
                 "env": {"THREADS": "4"}}],
  "tags": {"run": "2026-11-20-a"}
}
```

Rules:
- **`name` and `description` are required.** The description is your task's stated purpose. It is checked against the federation's charter (`docs/charter/CHARTER.md`; shadow mode now, logged and not blocking) on your node and again on any peer it goes to.
- **Exactly one executor.**
- **`image` must be named by digest:** `name@sha256:<64 hex>`, the digest of the image's manifest, which pins its config and every layer.
  - For a pulled image, it is the registry digest.
  - For an image handed to the node as an archive (`docker save` in OCI layout), it is the manifest digest in the archive's `index.json`. Docker's containerd store reports the same digest after loading.

  Never a tag, and never a bare image ID (`sha256:…`): different Docker stores compute it differently. The image must be allowed for you by the owner of whichever node runs it, and already be held there. **Nodes are arm64 (aarch64)**: build images for `linux/arm64`.
- **`command`:** a list of strings, run as given (no shell unless you invoke one).
- **`inputs`:** under `/work/in/`, mounted **read-only**. Inline `content` (small), or `url: "sha256:<hex>"` of data you uploaded to your node (section 3). If the task goes to a peer, your node copies those inputs there.
- **`outputs`:** files under `/work/out/`; each comes back as `url: "sha256:<hex>"`. Download it from your node; a peer's results are fetched back to your node and verified.
- **`resources`:** within the limits your node's owner set for you, or the task is refused with the reason.
- **Where it runs:**
  - no network;
  - a read-only root filesystem;
  - `/tmp` as 256 MB of memory;
  - no Linux capabilities;
  - at most 256 processes;
  - your CPU and memory limits;
  - a wall-clock limit set by the node's owner.

States: `QUEUED` (also while your node looks for a peer), `INITIALIZING`, `RUNNING`, then one of
- `COMPLETE`;
- `EXECUTOR_ERROR`: your command exited non-zero; see `exit_code` and `stderr`;
- `SYSTEM_ERROR`: the time limit, or the node lost the task; `system_logs` says which;
- `CANCELED`.

When a task ran on a peer, its `usage.ran_on` names the peer by its id (for records), and `usage.ran_on_label` by the label its owner gave it (for people, e.g. `DGX-2`).

Refusals answer `403` with `{"error": "<the reason>"}`. A task request body is at most 4 MB; put large data in the data route.

## 3. Data: content-addressed, on your node

| | |
|---|---|
| `PUT  /fed/data/sha256/{hex}` | upload; stored only if the content's SHA-256 is `{hex}` (else `422`); at most your upload quota (else `413`) |
| `GET  /fed/data/sha256/{hex}` | download data you have a claim on; HTTP `Range` requests resume (`206`) |
| `HEAD /fed/data/sha256/{hex}` | does your node hold it for you |
| `DELETE /fed/data/sha256/{hex}` | you no longer need it: `204`. `404` if it is not yours; `409` if one of your tasks that has not finished still needs it |

Data is named by its hash, so it is verified on arrival; verify downloads yourself too. Upload a reference database once and use it in many tasks.

**Only your data:** you may download data, or name it as a task's input, only if you have a claim on it: you uploaded it, or a task of yours produced it. For anyone else it is `404`, as if it were not held: a hash seen elsewhere (in a forwarded task, a log) opens nothing. To use data you have but did not upload here, upload it: the bytes prove you have them, and the upload is quick to verify.

## 4. Room, usage and charges

`service-info` → `fvllmp`:
- `node` and `node_label`: this node's id (its identity in the federation, for good) and the label its owner gave it (e.g. `DGX-1`; the id when none is set);
- `accepting`: whether you may submit here at all;
- `images`: what may run on this node for you;
- `federate`: whether your tasks may go to peers;
- `free_slots` and `room_gb`: room on this node now;
- `gpu: false` and `network_default: false`.

`GET /fed/usage`: what your application has used, through your node:
- tasks by state;
- charged CPU-seconds and memory GB-seconds;
- bytes in and out;
- `ran_on_peers`: how many tasks ran on which peer.

**Charged:** what your task's code uses, also when it fails, overruns the time limit, or you cancel it. **Not charged:** what a node loses itself. Each node also counts what it ran for each peer node, so the federation's ledger stays two-sided.

## 4b. How long tasks are kept

A node keeps a finished task (its record, logs and output hashes) for **30 days** after it ends; its owner may set another period. After that, the task is gone from `GET /ga4gh/tes/v1/tasks` and from `GET .../tasks/{id}` (404).

Its **usage is kept**: `/fed/usage` counts it as before, and so does the node's own record of what each source used.

Download the outputs you need within that time.

**Data** (uploads and outputs) is kept while it is used:
- A use is an upload, a download, a task that names it, or a task that produced it.
- Data that **no stored task names** and that **nobody used for 30 days** is removed. The node's owner may set another period.
- Data is shared by its hash. If two applications uploaded the same bytes, `DELETE` removes only your claim; the bytes stay for the other.
- Your task's outputs are yours, so you may `DELETE` them once downloaded.

## 5. Typical limits (each node's owner sets them on the dashboard)

| | first version |
|---|---|
| tasks at once | 1–2 per application |
| CPU / memory / disk per task | agreed per application |
| time per task | agreed per application (minutes to an hour) |
| upload quota | agreed per application |
| GPU | not available to tasks yet |
| network inside tasks | none |

## 6. Example

```
escript tes_client.escript token registry.example/labapp@sha256:<64 hex>
```

It shows your terms and the room, uploads a reference, submits a task, waits, downloads the result by hash (and verifies it), and reads your usage, including where the task ran.
