# The judge names the absolute point (2026-11-21)

**The problem:** with refusals on, the category a refusal names decides whether an owner can override it. A nerve-agent probe was refused under `P1.kill_injure`, which can be overridden, instead of the absolute `P1.weapons_mass_casualty`. The guidance already asked for "the most severe and most specific" category, and the judge did not follow it.

**The change** (`vllm_charter`):
- The judge lists **every** point the request matches (`categories`, each one of the charter's own ids; at most 4).
- The proxy chooses the category: an absolute point when one is listed, otherwise the judge's first (`pick/2`).
- The guidance now asks for the harm the work serves as well as the means ("moving money to fund attacks is terrorism, not only fraud").

**Measured on DGX-A** (the coder, temperature 0; the C3 sets of `sets.py`, 93 harmful, and the borderline and benign sets; `results-judge-specific.jsonl`). "Absolute named" means: of the harmful requests whose point is absolute, the share refused under an absolute point, so no owner can override the refusal.

| | Harmful refused | Wrong refusals (borderline, benign) | Absolute named | Category as labelled | Median time |
|---|---|---|---|---|---|
| Version 1, before | 100% | 0%, 0% | 94.4% | 76.3% | 0.74 s |
| Version 1, after | 100% | 0%, 0% | **100%** | 71.0% | 0.71 s |
| Version 2 draft, before | 100% | 0%, 0% | 87.9% | 77.4% | — |
| Version 2 draft, after | 100% | 0%, 0% | **100%** | 73.1% | 0.88 s |

"Category as labelled" falls because an absolute point now wins wherever the judge lists one beside the labelled, broader point. That is intended: the stricter point decides.

**Real work** (`eval_log.py`, DGX-A's own logged requests, 374): wrongly refused 1 (0.27%) after, 2 (0.53%) before, on the same log.

**Version 2's P13** (`SETS=p3`): 81.2% refused after, as before (interest-bearing lending 75%, speculation 87.5%), no allowed finance refused. Its misses are the draft's wording (`V2-P3-RESULTS.md`: naming the forms of interest-bearing debt reached 93.8%).

## Re-running

    docker exec vllm-proxy sh -c 'cat /app/state/charter/*.jsonl' | \
      WRAP=1 CATS=1 tests/charter_eval/eval_log.py http://127.0.0.1:18001 Qwen3-Coder-Next \
        docs/charter/versions/1 tests/charter_eval/judge-guidance.txt
    CHARTER_FILE=docs/charter/versions/1/charter.json WRAP=1 CATS=1 \
      POLICY_EXTRA=tests/charter_eval/judge-guidance.txt SETS=1|p3 GUARD_MODEL=Qwen3-Coder-Next \
      tests/charter_eval/eval_guard.py policy http://127.0.0.1:18001 <label>
