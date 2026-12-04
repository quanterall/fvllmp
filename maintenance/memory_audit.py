#!/usr/bin/env python3
"""Does this DGX's memory hold another DGX's work? (charter, operating rule 1)

    maintenance/memory_audit.py [--json] [--delete]

Until relay R4 (2026-11-21), a request this DGX ran for a partner could leave
a compaction summary in its TrajRAG memory. A partner's request is scheduled
here as "_federation:<model>", never as its own project, so this DGX's own
projects are exactly those with local requests in vllm-proxy's /projects.
A summary under any other project is not this DGX's own:

  foreign   its project never ran here, and this DGX's project counts began
            before the summary was written: another DGX's work
  unknown   written before this DGX's project counts began: cannot be told

--delete removes the foreign ones (TrajRAG's /api/delete, by project), never
the unknown ones. Exit 1 when foreign ones remain.
FVLLMP_PROXY_URL (http://127.0.0.1:18002), FVLLMP_TRAJRAG_URL
(http://127.0.0.1:17890).
"""
import collections
import json
import os
import sys
import urllib.request

PROXY = os.environ.get("FVLLMP_PROXY_URL", "http://127.0.0.1:18002")
TRAJRAG = os.environ.get("FVLLMP_TRAJRAG_URL", "http://127.0.0.1:17890")


def call(url, body=None, timeout=60):
    req = urllib.request.Request(url, json.dumps(body).encode() if body is not None else None,
                                 {"content-type": "application/json"} if body is not None else {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def audit():
    """-> {"memory": bool, own, foreign, unknown: {project_key: summaries}}"""
    try:
        traj = call(TRAJRAG + "/api/trajectories?limit=10000000")["trajectories"]
    except Exception:  # noqa: BLE001 - no TrajRAG here: nothing can be held
        return {"memory": False, "own": {}, "foreign": {}, "unknown": {}}
    p = call(PROXY + "/projects")
    local = {x["project_key"] for x in p.get("projects", []) if (x.get("requests") or 0) > 0}
    since = (p.get("global") or {}).get("since") or 0
    out = {"memory": True, "own": collections.Counter(), "foreign": collections.Counter(),
           "unknown": collections.Counter()}
    for t in traj:
        k = t["project_key"]
        kind = "own" if k in local else "foreign" if (t.get("created_at") or 0) >= since else "unknown"
        out[kind][k] += 1
    # A project with any summary from before the counts began stays unknown.
    for k in list(out["foreign"]):
        if k in out["unknown"]:
            out["unknown"][k] += out["foreign"].pop(k)
    return {k: dict(v) if isinstance(v, collections.Counter) else v for k, v in out.items()}


def main():
    a = audit()
    if "--delete" in sys.argv and a["foreign"]:
        for k in a["foreign"]:
            call(TRAJRAG + "/api/delete", {"project_key": k})
        a = audit()
    if "--json" in sys.argv:
        json.dump(a, sys.stdout)
        print()
    elif not a["memory"]:
        print("no TrajRAG memory on this DGX: nothing of another DGX's work can be held")
    else:
        n = lambda d: sum(d.values())
        print("own projects: %d (%d summaries)" % (len(a["own"]), n(a["own"])))
        print("another DGX's work: %d project(s) (%d summaries)%s" % (len(a["foreign"]), n(a["foreign"]),
              "; remove with --delete" if a["foreign"] else ""))
        for k, v in sorted(a["foreign"].items(), key=lambda x: -x[1]):
            print("  %s  %d" % (k, v))
        if a["unknown"]:
            print("written before the project counts began (cannot be told; kept): %d project(s), %d summaries"
                  % (len(a["unknown"]), n(a["unknown"])))
    sys.exit(1 if a["foreign"] else 0)


if __name__ == "__main__":
    main()
