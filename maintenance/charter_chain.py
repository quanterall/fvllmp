#!/usr/bin/env python3
"""May this node's owner accept this charter version? (docs/CHARTER-AMENDING.md)

    maintenance/charter_chain.py <new charter dir> <accepted charters dir>
    maintenance/charter_chain.py --next <charter dir> <accepted charters dir>

<new charter dir> holds CHARTER.md and charter.json; <accepted charters dir>
is vllm_proxy_otp/federation/charter: accepted/<hash>.json records and a frozen
copy of each accepted version in <hash>/. Prints "ok: ..." and exits 0, or
prints each reason and exits 1.

--next: the version this node's owner should accept next, as a directory:
the oldest one in <charter dir>'s chain not accepted here, the chain being
<charter dir> itself and its predecessors in <charter dir>/versions/*/ (each
kept byte for byte). A new node so accepts version 1, then 2, and so on;
a node that accepted them all gets <charter dir> back.

The rules, so that no owner or group of owners can weaken the charter for the
federation (only leave it):
  - The first version a node accepts is its root (version 1 of this
    federation has no "previous"). A node that has accepted a root refuses a
    different root: that would be another federation.
  - Every later version names its predecessor ("previous": <hash>), and the
    predecessor must be a version this node accepted.
  - The core never weakens: every category that is absolute in the
    predecessor (absolute_categories, with wildcards such as "P3.*", and the
    categories of principles marked absolute) must still exist in the new
    version and still be absolute there. Adding to the core is allowed.
"""
import fnmatch
import hashlib
import json
import os
import sys


def charter_hash(d):
    md = open(os.path.join(d, "CHARTER.md"), "rb").read()
    js = json.dumps(json.load(open(os.path.join(d, "charter.json"), encoding="utf-8")),
                    sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    return hashlib.sha256(b"dgx-federation-charter\n" + hashlib.sha256(md).digest()
                          + hashlib.sha256(js).digest()).hexdigest()


def categories(c):
    """Every refusal category id in the version."""
    return {r["id"] for p in c.get("principles", []) for r in p.get("refuse", [])}


def core(c):
    """The absolute categories, wildcards expanded against the version's own."""
    cats = categories(c)
    out = set()
    for pat in c.get("absolute_categories", []):
        out |= {x for x in cats if fnmatch.fnmatchcase(x, pat)}
        if pat in cats:
            out.add(pat)
    for p in c.get("principles", []):
        if p.get("absolute") is True:
            out |= {r["id"] for r in p.get("refuse", [])}
    return out


def check(new_dir, acc_dir):
    new = json.load(open(os.path.join(new_dir, "charter.json"), encoding="utf-8"))
    h = charter_hash(new_dir)
    accepted = sorted(f[:-5] for f in os.listdir(os.path.join(acc_dir, "accepted"))
                      if f.endswith(".json")) if os.path.isdir(os.path.join(acc_dir, "accepted")) else []
    if h in accepted:
        return ["ok: already accepted"], True
    prev = new.get("previous")
    if not prev:
        roots = [a for a in accepted
                 if not json.load(open(os.path.join(acc_dir, a, "charter.json"), encoding="utf-8")).get("previous")]
        if roots:
            return ["a different root charter (no \"previous\"): this node already accepted the root %s; "
                    "this would be another federation" % roots[0][:12]], False
        return ["ok: a root version (this node has accepted none yet)"], True
    if prev not in accepted:
        return ["its predecessor %s is not a version this node accepted" % str(prev)[:12]], False
    old = json.load(open(os.path.join(acc_dir, prev, "charter.json"), encoding="utf-8"))
    reasons = []
    new_cats, new_core = categories(new), core(new)
    for cat in sorted(core(old)):
        if cat not in new_cats:
            reasons.append("the core category %s is gone" % cat)
        elif cat not in new_core:
            reasons.append("the core category %s is no longer absolute" % cat)
    if reasons:
        return reasons, False
    added = sorted(core(new) - core(old))
    return ["ok: follows %s; the core is kept%s" % (prev[:12], (", and grows by " + ", ".join(added)) if added else "")], True


def next_to_accept(src, acc_dir):
    known = {}
    vdir = os.path.join(src, "versions")
    for d in [src] + ([os.path.join(vdir, x) for x in sorted(os.listdir(vdir))] if os.path.isdir(vdir) else []):
        if os.path.isfile(os.path.join(d, "charter.json")) and os.path.isfile(os.path.join(d, "CHARTER.md")):
            known[charter_hash(d)] = d
    chain, d = [], src
    while d is not None and d not in chain:
        chain.append(d)
        prev = json.load(open(os.path.join(d, "charter.json"), encoding="utf-8")).get("previous")
        d = known.get(prev) if prev else None
    for d in reversed(chain):
        if not os.path.isfile(os.path.join(acc_dir, "accepted", charter_hash(d) + ".json")):
            return d
    return src


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--next":
        print(next_to_accept(sys.argv[2], sys.argv[3]))
        sys.exit(0)
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    msgs, good = check(sys.argv[1], sys.argv[2])
    print("\n".join(msgs))
    sys.exit(0 if good else 1)
