# Security

## Reporting a vulnerability

Please report security problems **privately**, through GitHub's private vulnerability reporting: the repository's
**Security** tab → **Report a vulnerability**. Don't open a public issue for them.

Tell us what you found, how to reproduce it, and which commit. We'll answer within a week, and agree a date with you
before anything is disclosed. A problem in the federation's protocols affects every node, so please give the other
owners time to update.

The full picture, against whom and by what (cryptography, or a language model's judgement), with the open findings:
[docs/THREAT-MODEL.md](docs/THREAT-MODEL.md).

## What a node protects, by default

- **Every model request needs a token.** pearl (:8500) checks a client token on every request except `GET /health`;
  a token is limited to the projects it was issued for (`maintenance/pearl_token.sh`). pearl keeps only the tokens'
  SHA-256.
- **Every other web port is behind the gate's login** (ui-gate). The services themselves publish only on
  `127.0.0.1`.
- **Between nodes, TLS with pinned certificates** (:8402): a node talks only to the nodes its owner joined, each
  pinned by its certificate's fingerprint, read out between the two owners. There is no certificate authority.
- **A node takes no work from anyone** until its owner allows it: lending, accepting tasks and relaying are each the
  owner's setting.
- **Tasks from other nodes run in sandboxes:** rootless Docker, no network, resource limits, images pinned by
  digest and allowed by the owner.
- **Requests are checked against the Charter** before they run, once the owner has accepted it and turned the check
  on (`maintenance/federation.sh charter mode enforce`, a step of joining: `docs/JOINING.md`). A fresh node has it
  off: there is no accepted Charter yet to check against.
- **No outside service:** no cloud model, no central server, no third-party alerting. Alerts pass from node to node,
  encrypted.

## What is up to you

- **Everything on the node itself is trusted.** Its local users, and the stack's own containers, reach the services'
  loopback ports directly, without the gate's login; vllm-proxy's `/admin` endpoints, for example, have no token of
  their own. The gate guards what comes from the network. Run a node on a machine whose users you trust, and give
  other people the gate's guest logins or pearl tokens, not accounts on the machine.
- **The gate speaks plain HTTP.** Reach a node over a VPN or an SSH tunnel from networks you don't trust.
- **Keep your owner key offline** and its passphrase to yourself: it signs your Charter acceptance and your joins
  (`docs/OWNER-KEY.md`).
- **Choose your partners.** Join only nodes whose owners you know, and compare fingerprints by voice.
- **Keep the node updated:** `git pull` and `./deploy.sh`.
