# Passing the federation on: releases every node holds and vouches for

`MANIFEST.md`, principle 8: every node keeps the current release of the federation's software, verified, with its full source and its installer. It gives them to any machine whose owner wishes to join and accepts the principles. No code host, single server or company can stop the federation from growing.

This is how the software keeps that promise.

## What a release holds

`installer/make_release.sh` builds `fvllmp-<date>-<commit>/` (`docs/LAB-NODE.md`), which contains:
- **the installer and the images;**
- **`source.bundle`:** the full git history. `git clone source.bundle fvllmp` gives a working repository, so a node can rebuild and develop without GitHub or any other host;
- **`RELEASE.json`:** the version, the commit, and **the charter version the release carries** (its hash);
- **`SHA256SUMS`:** every file's hash;
- **`endorsements/`:** who vouches for it. These are added later, and are not part of the sums.

## Endorsements: no central signer

A release is trusted because **several independent owners checked it and signed it**, each with their node's key. These are the same keys their partners pinned and confirmed by voice.

```
maintenance/release.sh endorse <release dir>
```

An owner can endorse a release only when:
- its files match their checksums;
- it carries **a charter version this owner accepted**. So a release with a weakened or foreign charter cannot be endorsed by anyone who did not accept that charter, and no charter version can weaken the core (`docs/CHARTER-AMENDING.md`);
- **this node's latest L1 suite run** is at most 48 hours old and has no failure;
- the owner types `endorse` in a terminal. It is their own act.

The endorsement, `endorsements/<node>.json`, carries the node's certificate, so anyone can check it:

```
maintenance/release.sh verify <release dir>
```

`verify` checks the files and every endorsement, and lists each endorsing node with its certificate fingerprint. **Compare each fingerprint with what that node's owner reads out to you.** A signature only proves which key signed; the voice check proves whose key it is.

## Serving it

The owner passes on a release this node endorsed:

```
maintenance/release.sh serve <release dir>
```

- The release must be in the releases directory (`~/fvllmp-releases`, or `FVLLMP_RELEASES_DIR`).
- It points `current` at the release, writes the index that `fetch.sh` follows, and puts `fetch.sh` beside the releases.
- It switches on the gate's read-only server: `https://<host>:8403/release/current/`, with no login, GET only, and four downloads at once per address.
- The first time on a node, the gate needs its new mount: `docker compose up -d --no-deps ui-gate`.

## For a newcomer

1. Get `fetch.sh` from a node whose owner you have spoken to: `https://<node>:8403/release/fetch.sh`. **Read it**, it is short.
2. `bash fetch.sh https://<node>:8403`
   - It downloads the node's current release, resuming if interrupted.
   - It checks every file and every endorsement **with its own code**, not with anything downloaded.
   - It lists each endorsing node's fingerprint.
3. Call the owners of at least **two** endorsing nodes, and compare the fingerprints.
4. Run the installer (`docs/LAB-NODE.md`).

## When two nodes join

The join card names the node's release address. `join.sh accept` fetches that node's current release description and **its own endorsement**. It refuses the join if:
- the endorsement is not signed with the certificate on the card;
- or the release carries a charter version this node's owner has not accepted.

A node that does not pass the federation on is not accepted.

## A release that carries a charter draft (2026-11-21)

A release is built from the repository as it is, and the repository may hold a charter draft that no owner has accepted yet (version 2, under review). `RELEASE.json` names the head of the chain (`charter_hash`) and lists the whole chain (`charter_chain`, version 1 first).

- **`endorse`** accepts a release whose charter is accepted here, **or** one that follows a version accepted here without weakening the core. The check is `charter_chain.py`, run on the charter in the release's own `source.tar.gz`, whose hash must be the one `RELEASE.json` names. A weakened or foreign charter still cannot be endorsed.
- **`join.sh accept`** accepts a partner's release whose chain holds a version this owner accepted.

Endorsing such a release does not accept the draft. A node works under the versions its owner accepted and signed, and a draft takes effect only when both owners of a pair accept it.
