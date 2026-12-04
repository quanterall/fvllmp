# Getting started: from a DGX Spark to a member of the federation

One command takes you through everything: installing FVLLMP, your owner key, signing the Charter, joining a partner,
and sending a test task that runs on the partner's node.

```
git clone https://github.com/quanterall/fvllmp.git
sudo bash fvllmp/setup.sh
```

**This is an early release:** the first complete install on a new DGX Spark is not yet confirmed. If a step
stops in a way this guide does not explain, open a [GitHub issue](https://github.com/quanterall/fvllmp/issues) with
its output (`sudo bash fvllmp/setup.sh status` too); never include addresses, keys or passwords.

Each step checks what is already done and does only what is missing. If a step stops, it says why; fix it and run
the same command again. `sudo bash fvllmp/setup.sh status` shows where your node stands, and changes nothing.

## What you need

- **A DGX Spark with DGX OS,** as shipped: the NVIDIA driver, Docker and the NVIDIA Container Toolkit.
- **About 115 GB of free disk** in `/home`, and internet access to huggingface.co and the public image registries
  (about 77 GB of models, downloaded once).
- **An address your partners can reach:** a public address, or a VPN with them. Partners connect to port 8402.
- **A partner:** another owner whose node is in the federation (step 5 says how to find one).
- **An hour or two:** most of it is the models' download and the first build. You can leave it running.

## The six steps

| | Step | You are asked | It does |
|---|---|---|---|
| 1 | **install** | the node's name (for good) and its address | the node: the models, the agent memory, pearl, the gate, the task runner, the Owner page; then tests that each answers |
| 2 | **owner** | your name, and a passphrase twice | your owner key, encrypted with the passphrase |
| 3 | **charter** | to confirm you read it, the first 8 characters of its hash, your passphrase | you sign the Charter; your node checks every request against it |
| 4 | **tasks** | nothing | your node's test application, and the test image held for partners |
| 5 | **join** | the partner's card, the fingerprint they read you, your passphrase, their reply | you and the partner trust each other's nodes |
| 6 | **test** | nothing | a small task goes to your partner, runs there, and its output comes back |

Each step can also be run alone: `sudo bash fvllmp/setup.sh <step>`.

### 1. install

The node's **name** is its identity in the federation and never changes: lowercase letters, digits and `-` (e.g.
`cellgen-1`). Its **address** is what other nodes and your browser use.

At the end the node runs on its own and takes no work from anyone. It prints the dashboard's address
(`http://<address>:9200/`) and where the gate's login is (`/home/fvllmp/dgx-spark/.env`, `UI_GATE_PASSWORD`).
[LAB-NODE.md](LAB-NODE.md) explains each of the installer's nine stages.

### 2. owner

Your owner key signs what only you decide. It is encrypted with your passphrase, so nobody who runs the machine can
sign for you, a person or a program. **Keep the passphrase safe: it cannot be recovered.**
More: [OWNER-KEY.md](OWNER-KEY.md).

### 3. charter

**Read the Charter first:** [charter/CHARTER.md](charter/CHARTER.md). It is based on the Universal Declaration of Human
Rights. You confirm you read it by typing the first 8 characters of its hash, and sign it with your owner key. Versions
are accepted in turn, oldest first, so you may be asked more than once.

Then your node checks every request against it (enforce mode). A request it refuses is answered as refused. You see
each refusal on the Owner page, `https://<address>:9240/`, and can override one that was wrong, signed with your key.
The Charter's core can't be overridden.

### 4. tasks

Your node gets a test application, `fvllmp-test`. It may send tasks to partners and runs nothing here, so its test
tasks always go to a partner. Its token is in `/home/fvllmp/.config/fvllmp/fvllmp-test.token`.

The test image (a small Alpine Linux, pinned by digest) is fetched ahead, so that partners' test tasks can run on your
node once you allow them.

### 5. join

**Finding a partner:** any member can be your partner. If you know none yet, open an issue on
[github.com/quanterall/fvllmp](https://github.com/quanterall/fvllmp/issues) titled "Joining: <your node's name>"; the
owner of the federation's first node answers. Don't put addresses or keys in the issue. Agree with your partner on
how you reach each other's port 8402: a public address, or a VPN between you.

**Both of you run `sudo bash fvllmp/setup.sh join` at the same time,** on the phone with each other:

1. The script writes your **card** (`/home/fvllmp/fvllmp-join/<your node>.card.json`). Send it to your partner by
   any channel: mail, a messenger, a USB stick. It holds no secret.
2. **Read each other your fingerprints,** by phone or in person, never over the channel the cards went on.
3. Give the script the path of **their card**; type the first 20 characters (five groups of four) of the fingerprint they read you, and your
   passphrase. It checks their certificate and their signed Charter before it trusts anything.
4. The script writes your **reply**; send it to them, and give the script the path of **their reply**. Your nodes now
   trust each other.
5. The script asks whether your partner may run the test image on your node (1 CPU, 1 GB, 2 minutes, no network).
   **Say yes on both sides** for test tasks to run both ways.

Joining lends nothing else. What a partner may do on your node is yours to decide: see "Afterwards".
More: [JOINING.md](JOINING.md).

### 6. test

The script sends a test task: it writes a greeting and the time. Your node sends it to a partner that allows the
test image, waits for it, fetches the output back, verifies it by its hash, and shows it:

```
[  ok  ] the task ran on <partner>
  its output, fetched back and verified by its hash:
    hello from the federation, sent by <your node>
    Thu Dec  4 10:00:00 UTC 2026
```

If it is refused, the partner has not allowed the test image for your node yet (step 5, point 5, on their side).

## Afterwards

- **Your programs and agents** use the models through pearl, a token each:
  `sudo -u fvllmp /home/fvllmp/dgx-spark/maintenance/pearl_token.sh add <name> <project path>`.
- **Lending model slots** to partners when your node has room:
  `sudo -u fvllmp /home/fvllmp/dgx-spark/maintenance/federation.sh lend <model> <slots>`.
- **Partners' tasks:** which images and limits each partner gets, on the tasks page `http://<address>:9230/owner/`.
- **Your own applications' tasks:** [TASKS-INTERFACE.md](TASKS-INTERFACE.md).
- **Updating the node:** `sudo bash fvllmp/setup.sh install` after a `git pull` in your clone.

## When something stops

| What it says | What to do |
|---|---|
| `run it with sudo` / `run it in a terminal` | it needs root, and a terminal to ask you things |
| a stage of the installer stopped | it says why; fix it and run again (or `setup.sh install --from <stage>`) |
| `not accepted (nothing changed)` while joining | a fingerprint or passphrase did not match, or your partner signed another Charter version: compare `setup.sh status` on both sides |
| the test task was refused, or ended as `SYSTEM_ERROR` | the partner has not allowed the test image for your node, or their node is not reachable on 8402 |

More about the federation: [FEDERATION.md](FEDERATION.md); security: [../SECURITY.md](../SECURITY.md).
