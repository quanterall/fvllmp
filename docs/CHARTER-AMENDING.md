# Amending the charter

The charter (`docs/charter/CHARTER.md` and `charter.json`) is the federation's binding text. This explains how a new version comes about, what no version may do, and how owners move to it. The software enforces the rules in `maintenance/charter_chain.py`, through each owner's own `federation.sh charter accept`.

## A version is its hash

A version is identified by a hash over `CHARTER.md` and `charter.json`:
- Changing a comma makes a new version, and the old one is never altered.
- Version 1 is `9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb`. DGX-A and DGX-B have accepted it.
- Version 2 is `e3acd8102a245a8ef1bca97943ff467721fc19ea3025756c762d5d02af26412d` (2026-12-04; DGX-A's owner accepted it on 2026-12-04). It follows version 1: P1 (protect human life), P2 (no violence), P5 (protect children), P6 (equality and non-discrimination) and P9 (freedom of thought, expression, religion and assembly) become absolute; a new absolute P13 (non-commercial reciprocity) adds **no lending or debt with interest** and **no financial speculation**; a new P14 (human control of AI) and P15 (protect life and the living world, on Earth and beyond) protect people and life from misuse of AI, their gravest parts absolute; a new absolute P16 (other civilisations): learn from them and send them messages, never join, disturb or harm them unless they directly threaten humanity; a new absolute P17: no military work; a new absolute P18: no harm to living beings, in body or mind, extraterrestrial ones included; a new absolute P19 and operating rule 8: altruistic projects protected and supported; and children first, whenever principles must be weighed or actions ordered. (Earlier drafts, `affe4b65…`, `bf5827bd…`, `1d652df1…`, `3b8a0994…`, `3af3ee6d…`, `7183b535…`, `f9bc814d…`, `351a41ae…`, `e7504d35…`, `d7405ab1…` and `4c250d74…`, were accepted by nobody.)
- Version 3 is `a299cbebdb53c851ada36cde0f0b0faa0292637f24f04834e707b0beab823c9b` (2026-12-04; nobody has accepted it yet). It follows version 2 and changes only the title, to "Charter of the FVLLMP federation".
- **Never edit an accepted version's files in place.** It would invalidate every owner's signed acceptance of it, and nodes would stop working together.

## No vote, but no weakening

There is no central authority and no vote:
- Each owner accepts each version personally, signed with their node's key.
- Two nodes work together only while they share a version both accepted.

Nobody, and no group, can therefore impose a version on anyone. At most, a group could leave and form another federation.

The software adds a **chain** and a **core that cannot weaken**.

| Rule | What the software checks |
|---|---|
| Every later version names its predecessor | `"previous": "<hash>"` in `charter.json`, and the predecessor must be a version this node's owner accepted |
| The core never weakens | Every category that is absolute in the predecessor still exists and is still absolute |
| One root | A node that accepted version 1 refuses any other root (no `"previous"`): another federation |

**What counts as absolute:**
- `absolute_categories`, with wildcards: `P3.*` means every P3 category of that version;
- every category of a principle marked `"absolute": true`.

In version 1 that is:
- `P1.weapons_mass_casualty`;
- `P3.trafficking`, `P3.forced_labour`, `P3.sexual_exploitation` and `P3.ownership_control`;
- `P5.sexual_minors`.

**A new version may:**
- reword the text;
- add principles and categories;
- **add to the core**, by marking more categories absolute.

Once added, those are core too: no later version may remove them.

**A new version may not remove anything from the core.** The software refuses it with the reason, before the owner is even shown the text.

## Signed by the owner, not only by the node

An acceptance is the owner's act. Since the owner key (2026-11-20), the owner
signs it with that key, besides the node's signature:
`fvllmp-charter-owner|<hash>|<node>|<accepted_at>|<accepted_by>`. It names
no certificate: the owner binding ties owner and node, so a key change of the
node keeps the owner's signature valid.

- A partner's acceptance counts only if an owner signature it carries checks
  against the owner key pinned for that partner (at the join, or
  `owner.sh pin`).
- **Acceptances made before the owner key** (version 1 on DGX-A and DGX-B)
  carry only the node's signature. The owner signs them afterwards, nothing
  accepted anew: the Owner tab's Step 4 ("Sign it with my owner key"), or
  `federation.sh charter owner-sign <hash>`. `charter verify` and the L1
  suite (section H) show what is still unsigned, here and at each partner.
- **Once every partner has signed,** each owner may require it:
  `federation.sh charter require-owner on`. From then on, a partner's
  acceptance signed by its node alone does not count, and work with it stops
  until its owner signs.

## Where the versions are

- `docs/charter/` is the **current** version.
- `docs/charter/versions/<n>/` keeps **each earlier version, byte for byte** (its hash must not change). A new node needs them: it accepts version 1 first, then each later one, because every version names its predecessor.
- `federation.sh charter accept` with no directory, and the Owner tab's Step 4, offer the oldest version of the chain this node has not accepted yet (`charter_chain.py --next`).
- The proxy's charter checks judge with the **latest** version this node accepted (its frozen, signed copy), never with an unaccepted text.

## Making a new version (for example after the lawyer's review)

1. Copy the current `docs/charter/CHARTER.md` and `charter.json` into `docs/charter/versions/<its number>/`, unchanged. Then edit the text and `charter.json` in `docs/charter/`.
2. In `charter.json`, set `"version"` to the next number, and `"previous"` to the hash of the version it follows (the hashes are above).
3. Check it on a node: `python3 maintenance/charter_chain.py <the new directory> vllm_proxy_otp/federation/charter`. It says `ok: follows …` or lists what breaks the rules.
4. Publish it with **what changed and why**, so every owner can judge it.

## Moving to it

1. **Each owner reads it and accepts it** on their node: `maintenance/federation.sh charter accept <the new directory>`.
2. **During the change, a node holds both versions**, the old and the new. Its links keep working with owners who have accepted only the old one: two nodes work together while they share any version.
3. Once the owners an owner works with have accepted the new version, that owner may **retire** the old one: `federation.sh charter retire <old hash>`. Links with anyone who has not accepted the new version then stop, by that owner's choice.

The version most owners have signed is, visibly, the federation's charter: an agreement by signature, not by vote.
