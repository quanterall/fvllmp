# The owner's key

A node has two keys:

| Key | File | Used for | Protected by |
|---|---|---|---|
| **the node's key** | `vllm_proxy_otp/federation/tls/node.key` | the node's TLS with its partners, around the clock | file permissions only: the gate and vllm-proxy use it without a person |
| **the owner's key** | `~/.config/fvllmp/owner.key` | **the owner's own acts** | a **passphrase only the owner knows**: the file is encrypted |

Anything working as the node's account could sign with the node's key, and that includes an AI session operating the node. It cannot sign with the owner's key without the passphrase. So what the owner key signs, the owner signed.

## From the dashboard: the Owner tab

Everything below can be done on the **Owner page**, `https://<this node>:9240/` (`owner_agent_otp`, through the gate, the operator's login only; the dashboard's **Owner** tab opens it), step by step, with an explanation on each step.

**It is HTTPS:** the page signs with the browser's own crypto, which browsers give only to secure pages (over plain `http://` to an address, it is missing, and nothing can be signed). The certificate is the node's own: the browser warns the first time; its fingerprint is the node fingerprint you compare when joining. Plain `http://…:9240` is sent on to `https://`.

1. **Create your owner key:** your name, and a passphrase twice.
2. **Endorse** the release this node passes on.
3. **Serve** it.
4. **Collect** your partners' endorsements.
5. **Partners:**
   - download your card;
   - check a partner's card, compare the fingerprint on the phone, then accept (you sign your consent) and download the reply;
   - finish with their reply;
   - pin a partner's owner key.
6. **The charter:** acceptances you made before your owner key are listed to sign with it (nothing is accepted anew); the charter checks and their refusals, with "Override" for one that was wrong (signed; never in the charter's core); read a new version, see whether it may be accepted (it names the version before it and never weakens the core), type the first 8 characters of its hash, and accept it with your owner key. A version that weakens the core is shown as not acceptable and is refused.
7. **This node's key:**
   - change it: your owner key signs the statement, which you download and send to every partner, and you read them the new fingerprint;
   - when they have all accepted, switch (signed again);
   - a partner's change: check their statement, compare the fingerprint, accept with your owner key, and press "they switched" once they have.
8. **Relay** (docs/RELAY-DESIGN.md): what you consent to (send your overflow of a model through relays, relay for your partners, serve a model to DGXs you never paired with), signed with your owner key; the slots for relayed work; DGXs you block; what is reachable through your partners, and the last relayed requests.

With an owner key, accepting a node, pinning an owner key, accepting a charter, changing keys and consenting to relay are your acts, as on the command line: they are signed with your owner key.

**Your passphrase never leaves your browser.**
- The page makes your key in the browser, encrypts it there with your passphrase (the same format as `owner.sh`), and the node keeps only the encrypted file.
- To sign, the page fetches that file, opens it with your passphrase in the browser, and signs there (`owner-crypto.js`, the browser's own Web Crypto).
- The node receives only the signature, and checks it with the same scripts the command line uses before acting. A signature that does not check changes nothing.

The command line below stays available; both read and write the same files.

**Install** (once per node, with sudo; then the tab works):

```
sudo bash owner_agent_otp/install.sh <owner_agent release tar.gz>
```

The release comes from `cd owner_agent_otp && rebar3 tar`.

## Making it

```
maintenance/owner.sh init "<your name>"
```

- It asks for a passphrase twice, then twice more, to make and sign the **binding**: a public statement, signed by the node's key **and** the owner key, that this owner key belongs to this node's owner (`vllm_proxy_otp/federation/owner/owner.json`).
- Keep the passphrase safe, and a copy of `owner.key` (it is encrypted) somewhere only you can reach.
- `maintenance/owner.sh show` displays the binding and checks it.

## What it signs

| Act | With an owner key |
|---|---|
| Accepting the charter (`federation.sh charter accept`) | the acceptance record also carries the owner's signature; a partner checks it at joining |
| Endorsing a release (`release.sh endorse`) | the endorsement carries the owner's signature and the binding; `release.sh verify` and `fetch.sh` show the owner's name and refuse an owner signature that does not check |
| Joining (`join.sh card`, `accept`) | the card carries the binding; the partner checks it and **pins the owner key** |
| Changing the node's key (`join.sh rotate`) | the statement must also be signed by the owner key; a partner that pinned it refuses a change signed by the node key alone. **A stolen node key cannot take over the node's identity.** |

**Still on the node's key:** the continuous charter check between peers. `vllm-proxy` verifies the node signature on each poll.

## For nodes joined before the owner key

A partner pins the owner key at joining. For links that already exist (DGX-A and DGX-B), the owners exchange their bindings (`vllm_proxy_otp/federation/owner/owner.json`; nothing secret). Then each runs:

```
maintenance/owner.sh pin <their node> <their owner.json>
```

It checks the binding against the certificate pinned for that node, and asks for the owner key's fingerprint as the other owner reads it out.
