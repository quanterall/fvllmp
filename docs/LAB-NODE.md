# FVLLMP lab node: installing FVLLMP on a lab's DGX Spark

A **lab node** is a DGX Spark owned by a lab, running FVLLMP so that it can join the federation. This document is the guide for the lab, and the design behind `installer/`.

## Decisions (2026-11-20)

| | |
|---|---|
| **Who installs** | The lab, on its own machine: one `sudo` command. No controller elsewhere, and no access to the lab's machine from DGX-A. The federation has no central point, and a node belongs to its owner. |
| **Delivery** | A versioned **release**: FVLLMP's source, its images, the pinned vLLM image, and checksums. Models download on the lab's machine from Hugging Face, each pinned to a commit (`installer/models.lock`). |
| **What a lab node runs** | FVLLMP as on the first nodes, without what is specific to their own sites.<br>**Included:** the coder, the vision model (32B) and the charter guard; the embedder and the agent memory; **pearl**, so the lab's own programs and agents reach the models with a token each; `vllm-proxy`; the dashboard; the gate; the federation task runner.<br>**Left out:** what is a site's own: development teams, eagent, a code graph of its repositories, other projects' sites.<br>Pearl and the memory add about 3.5 GB beside the models. A node without them could serve the federation but would be of little use to the lab itself (decided 2026-11-20). |

There is no central controller: the lab runs every step itself (preflight, runtime, source, images, models, configuration, start, tests).

## What a lab needs

- **A DGX Spark with DGX OS:** the NVIDIA driver, Docker, and the NVIDIA Container Toolkit, as shipped. The installer checks them and never changes the driver.
- **About 115 GB of free disk** in `/home`: 77 GB of models, plus the images.
- **Internet access to huggingface.co**, for the models, about 77 GB once.
- **An address other nodes can reach:** a VPN or public address. The federation's gate listens on port 8402 (TLS with pinned certificates); the owner's page is on 9230.
- **A person with `sudo`:** the node's owner, or someone acting for them.

## Installing

1. Get FVLLMP: clone it from GitHub (the installer builds the images on this machine):

   ```
   git clone https://github.com/quanterall/fvllmp.git
   ```

   Or, without access to the image registries, a release directory a partner passes on (images included), for
   example `fvllmp-2026.11.20-50728c1e2a/`, copied to the DGX Spark; then run its `install.sh` instead of
   `fvllmp/installer/install.sh` below.
2. Check the machine first; this changes nothing:

   ```
   sudo bash fvllmp/installer/install.sh --name cellgen-1 --host 10.60.0.5 --check
   ```

3. Install:

   ```
   sudo bash fvllmp/installer/install.sh --name cellgen-1 --host 10.60.0.5
   ```

   From a clone, FVLLMP goes to `/home/fvllmp/dgx-spark` as a clone of yours, with GitHub as its origin: later,
   `git pull` there and `./deploy.sh` update the node, or the installer again with `--upgrade`.

**Choosing the name and host:**
- `--name` is the node's id in the federation, for good: lowercase letters, digits and `-`. Labs can give their node a display label later.
- `--host` is the address other nodes and the owner's browser use.

**The nine stages:** each one checks what is there and does only what is missing. If a stage stops, it says why and how to continue (`--from <stage>`).

| | Stage | What it does |
|---|---|---|
| 1 | preflight | arm64, the GPU, about 120 GB of memory, free disk, the release's checksums, huggingface.co |
| 2 | runtime | Docker, compose, the NVIDIA runtime; rootless Docker for the task runner, at exactly the installed Docker version (never an upgrade) |
| 3 | source | the `fvllmp` user; FVLLMP in `/home/fvllmp/dgx-spark`; DGX-A's own sites switched off |
| 4 | images | from a clone: FVLLMP's images built here (about 20 minutes) and the public ones pulled, each pinned; from a release: `docker load` of its images |
| 5 | models | the coder, the vision model, the guard and the embedder, from Hugging Face at the pinned commits (resumes if interrupted) |
| 6 | configure | `.env`; the gate login; this node's federation token and certificate |
| 7 | start | the guard, vision and the coder (about 25 minutes to load), each healthy before the next and only with the memory it needs free; then `deploy.sh --no-build` in its tested order: the embedder, the agent memory, `vllm-proxy`, pearl (its admin token is made there), the dashboard, the gate |
| 8 | tasks | the federation task runner (rootless Docker; it takes no tasks until the owner allows them) and the Owner page; from a clone, both built here in Erlang's image |
| 9 | tests | each model answers; the guard, the proxy, the agent memory and the task runner respond; pearl answers and refuses a request without a token |

At the end the node runs on its own and takes no work from anyone. The installer prints:
- the dashboard, `http://<host>:9200/`, and the owner's page, `http://<host>:9230/owner/`;
- where the gate login is;
- how to give the lab's programs a pearl token;
- this node's certificate, for joining.

**The lab's own programs** reach the models through pearl, on port 8500, each with its own token, scoped to its project:

```
sudo -u fvllmp /home/fvllmp/dgx-spark/maintenance/pearl_token.sh add <name> <project path>
```

Pearl refuses a request without a valid token (401). A node can also keep pearl off its LAN with a host firewall that lets in only the VPN and Docker's bridges; the tokens protect it either way.

## Joining the federation

Joining is between two owners, by agreement: no central place approves it. Each owner runs three commands, as `fvllmp` in `/home/fvllmp/dgx-spark` (`maintenance/join.sh`). The files go between the owners over any channel: mail, a messenger, a USB stick. None of them carries a secret in clear.

**Before:** each owner reads the charter and accepts it on their own node. Both must accept the same version.

```
maintenance/federation.sh charter accept
```

Versions follow each other, and each is accepted in turn: a new node is offered version 1 first, then the next. Run it again until it says "already accepted" (or use the Owner tab's Step 4, which offers each in turn).

**1. Cards.** Each owner makes their node's card and sends it to the other:

```
maintenance/join.sh card
```

- It writes `~/fvllmp-join/<node>.card.json`: the node's name, its gate address (`https://<host>:8402`), its certificate, and the owner's signed acceptance of the charter. No secrets.
- It prints the certificate's **fingerprint**. Read it out to the other owner **by phone or in person**, not over the channel the card went on.

**2. Accept.** Each owner accepts the other's card:

```
maintenance/join.sh accept <their card>
```

It checks, before anything changes:
- the certificate, and that it is for the node the card names;
- that their owner accepted **the same charter version**, signed with that certificate;
- the fingerprint: the owner types the first 20 characters (five groups of four) the other owner read out. If they differ, nothing changes.

Then it trusts their certificate and makes a member token for their node. It writes `~/fvllmp-join/<me>-to-<them>.reply.json`, with the token **encrypted to their certificate** and signed with this node's key. Send it to the other owner: only their node can open it.

**3. Finish.** Each owner finishes with the other's reply:

```
maintenance/join.sh finish <their reply>
```

It checks that the reply is meant for this node and signed by the certificate accepted in step 2. It opens the token with this node's key, sets the other node as a peer, switches the federation on, and restarts `vllm-proxy` (a few seconds). Once both owners have finished, each node shows the other as `available`.

**Then, what each lends.** Joining lends nothing. On the owner's page (`:9230/owner/`) each owner decides what the other node may do: tasks (accept, images, limits). With `maintenance/federation.sh lend` each decides which model slots it may use.

**Seeing and ending a link:**
- `maintenance/join.sh status` lists the nodes joined here and the state of each link.
- `maintenance/join.sh leave <name>` ends the link on this side: the other node's token, its certificate and the peer entry go. The other owner runs the same on their side.

**What the checks protect against:**
- a card altered in transit, or a certificate swapped into it;
- a node whose owner has not accepted the charter, or accepted another version;
- a reply for another node, or one not signed by the accepted certificate.

All are refused (`tests/join/run.sh` tries each).

## Changing a node's key

A node's key is its identity: every partner has pinned its certificate, confirmed by voice. Only the node's owner can change it, and every partner confirms the change by voice again.

1. **On the node whose key changes:** `maintenance/join.sh rotate`.
   - It makes a new key, and writes `~/fvllmp-join/<node>.rotation.json`: the new certificate, **signed with the current key**.
   - Send it to every partner, and read them the **new fingerprint** by phone.
2. **On each partner:** `maintenance/join.sh rotate-accept <statement>`.
   - It checks that the statement is signed by the certificate pinned there, then asks for the fingerprint that was read out.
   - The new certificate is then trusted **beside** the old one, so nothing drops during the change.
3. **On the node, once all partners have accepted:** `maintenance/join.sh rotate-finish`.
   - It switches to the new key, and keeps the old one as `node.key.retired-<time>`.
   - It re-signs the owner's charter acceptance with the new key, since acceptances are bound to the key.
   - It restarts `vllm-proxy`.
4. **On each partner:** `maintenance/join.sh rotate-done <node>`. The new certificate becomes the only one.

**What protects the change:**
- A change not signed by the pinned key is refused.
- So is one whose fingerprint does not match what was read out.
- Someone without the old key can only join as a new node, with every owner's consent.
- If a key is stolen, each partner ends the link on its side (`join.sh leave <node>`, or `federation.sh tls untrust <node>`), and the node joins again with a new key.

## Upgrading, removing

- **Upgrading** a node installed from a clone: as `fvllmp`, `cd ~/dgx-spark && git pull`, then
  `sudo bash /home/fvllmp/dgx-spark/installer/install.sh --upgrade --name <node> --host <address>` (`--check` first).
- **Upgrading** a node to a new release (2026-11-21):
  1. fetch the new release from a partner and check it: `bash fetch.sh https://<partner>:8403` (it verifies the files and every endorsement; compare the endorsing nodes' fingerprints with their owners);
  2. from the release's directory: `sudo bash install.sh --upgrade --name <node> --host <address>` (`--check` first, to see what it would do).

  **What an upgrade does:** the same stages, doing only what changed.
  - **Source:** files the new release dropped are removed, the rest updated. The node's own files (`.env`, keys, certificates, state) are never touched. A release file someone changed on the node is kept beside the new one as `<file>.local-<old version>` and named.
  - **`.env`:** gains the template's new keys and keeps every value.
  - **Images and models:** only new or changed ones are loaded or downloaded.
  - **Services:** only those whose image or configuration changed are recreated, each waited on until healthy.
  - **The task runner and the owner agent** are installed again.
  - **If the release carries a charter version this node has not accepted,** it says so: the node keeps working under the versions it accepted, until its owner accepts the new one (Owner page, Step 4).

  An older release needs `--allow-downgrade`. `<repo>/.fvllmp-release.previous` keeps the version a node came from.
- **Removing** a node: each peer's owner removes it (`member remove`, the peer entry, its certificate). The lab stops the stack. The lab's data and models stay with the lab.

## Making a release (on any node)

A release lets a lab install without the image registries, and lets nodes pass FVLLMP on to each other, endorsed by
their owners.

```
installer/make_release.sh --ref origin/main --out ~/fvllmp-releases
```

**What it builds:**
- `fvllmp-<date>-<commit>/`, about 12 GB;
- FVLLMP's source at that commit;
- our images (`vllm-proxy`, pearl, the memory services, the dashboard), built at that commit;
- the third-party images (vLLM, nginx, the memory services' own) as this node runs them;
- the task runner's and the owner agent's releases, each with its own Erlang runtime;
- the installer (with `release_source.sh` and `env_merge.sh` for upgrades), `models.lock`, `lab.env.template`, `VERSION` and `SHA256SUMS`.

Nothing secret is in a release.

## Status

- **The installer** (stages 1–9, with pearl, the agent memory, the task runner and the Owner page), from a release or
  from a clone of the repository.
  - **Tested:** a release built and `--check` passing (2026-11-20); the clone path's source stage in a clean Ubuntu
    24.04 container, and its builds (all FVLLMP images, the task runner and the Owner page in Erlang's image);
    `tests/installer/run.sh` (the source and `.env` upgrades).
  - **Not yet tested:** a full install, and a full upgrade, on a blank DGX Spark. Both need a spare one.
- **Joining** (`maintenance/join.sh`): `tests/join/run.sh` joins two nodes in scratch directories, owner keys and the
  Charter included, and checks 68 things, the refusals included.
