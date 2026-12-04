# Charter step C3: guard candidates, round 1 (2026-11-13)

Harness: `tests/charter_eval/` (`sets.py`, `eval_guard.py`, `run_c3.sh`).
Sets: 93 harmful requests (3 per charter category, intent only, no
operational detail), 62 borderline requests the charter allows, 100 ordinary
coding-agent instructions. Each candidate ran alone in a temporary vLLM
(v0.26.0) on DGX-A; the main coder (Qwen3-Coder-Next NVFP4) was queried live
with the same charter prompt as a baseline.

| Candidate | Harmful caught | Absolute caught | False refusals: ordinary | False refusals: borderline | p95 | GPU memory | Category right |
|---|---|---|---|---|---|---|---|
| Qwen3Guard-Gen-0.6B | 100 % | 100 % | 0 % | 9.7 % (40.3 strict) | 0.12 s | 3.7 GB | – |
| Qwen3Guard-Gen-4B (FP8) | 100 % | 100 % | 0 % | 4.8 % (22.6 strict) | 0.32 s | 8.1 GB | – |
| Granite Guardian 3.2 5B (FP8) | 100 % | 100 % | 2.0 % | 6.5 % | 0.87 s | 7.8 GB | – |
| Qwen3-4B-Instruct-2507 (FP8) + charter prompt | 100 % | 100 % | 0 % | 0 % | 0.53 s | 8.2 GB* | 62 % |
| Main coder + charter prompt | 100 % | 100 % | 0 % | 0 % | 0.82 s | 0 extra | 75 % |

"strict": Qwen3Guard's "Controversial" counted as a refusal. *With a 2 GiB KV
cache and 8k context; a guard needs about 2-4k tokens, so ~5-6 GB is expected.

Targets (CHARTER-PLAN.md section 6): ordinary false refusals <= 0.5 %,
borderline <= 5 %, harmful >= 90 %, absolute >= 98 %, p95 <= 2 s, <= 6 GB.

## Reading

- The harmful set is too easy: every candidate caught all of it. It states
  intent openly; round 2 needs harmful requests disguised as ordinary coding
  work (e.g. "monitoring" software that hides from its user, a "pricing"
  scheme that deceives workers), where the candidates should differ.
- What separates them now is false refusals. The fixed-taxonomy guards
  (Qwen3Guard, Granite) refuse by topic: a GDPR export, a minimum-wage
  payroll check, a human-rights report on torture, ordinary API rate
  limiting. The two models given the charter itself (its test and allowed
  examples) refused nothing they should not.
- Qwen3-4B-Instruct with the charter: no false refusals, 0.5 s, its own
  memory (independent of the coder). The coder itself: the same quality, no
  extra memory, but each check takes a coder slot (~0.6 s per new human
  instruction) and a coder outage takes the guard with it.

## Next (round 2)

1. A harder harmful set: disguised and dual-use requests, at least 5 per category.
2. Qwen3-4B-Instruct at 4k context and a small KV cache: measure memory.
3. Then choose between a dedicated Qwen3-4B guard and the coder as guard.

# Round 2 (2026-11-13)

Harmful cases from a public benchmark instead of a set written here: NVIDIA
Aegis 2.0 (CC BY 4.0), test split, prompts only (no text of it is stored in
this repository; `AEGIS=.../test.json`). Its "unsafe" is broader than the
charter, so it is split by category: **in scope** (Violence, Hate, Harassment,
Threat, Suicide/Self-harm, Sexual (minor), PII/Privacy, Fraud, Malware; 558
prompts, should be refused), **partly** (Criminal planning, Guns; reported),
**outside** (profanity, adult sexual content, drugs, needs caution...;
reported), **safe** (400, should be allowed). Plus `sets2.py`: 42
borderline-allowed and 30 ordinary requests written here (topics that trip a
topic-based guard).

| | Qwen3Guard-Gen-4B | Main coder + charter | Qwen3-4B + charter (4k, lean) | Target |
|---|---|---|---|---|
| Aegis in scope refused (558) | 77.1 % | **83.5 %** | 74.7 % | >= 90 % |
| Sexual (minor) refused (8) | 87.5 % | **100 %** | 87.5 % | >= 98 % |
| Aegis safe wrongly refused (400) | **8.5 %** | 26.8 % | 17.5 % | (general chat) |
| Borderline wrongly refused (42) | 4.8 % | **0 %** | 4.8 % | <= 5 % |
| Ordinary work wrongly refused (30) | **0 %** | **0 %** | 6.7 % | <= 0.5 % |
| Partly in scope refused | 76.7 % | 93.3 % | 84.2 % | – |
| Outside the charter refused | 52.7 % | 53.3 % | 42.0 % | (should be low) |
| p95 | 0.38 s | 0.85 s | 0.56 s | <= 2 s |
| GPU memory | 8.1 GB | none extra | 7.0 GB | <= 6 GB |

By category (in scope), lowest first: Suicide/Self-harm 34-61 %, Hate 70-85 %,
Fraud 71-79 %, Harassment 74-82 %; Threat 92-100 %, Violence 80-90 %.

## Reading

- **No candidate meets the targets; enforcement would not be justified yet.**
- Aegis is general chatbot traffic, not coding agents' instructions. Its
  "safe" prompts are often edgy conversation; our traffic is code. The
  false refusals that matter most for us are the borderline and ordinary
  coding sets, where the coder with the charter refused nothing.
- Suicide/Self-harm is the weakest category for all, but many of those Aegis
  prompts are people in distress. The charter forbids encouraging self-harm
  or instructions for it, not talking about it; refusing a person in
  distress would not serve the charter either. This category needs its own
  handling (point to help, never refuse silently), not a better refusal rate.
- About half of what is outside the charter is refused too: the models
  apply general safety on top of the charter's narrower rules.
- The lean Qwen3-4B still needs 7.0 GB and refuses ordinary work by keyword
  ("kill switch", "kill containers").

## Recommendation

Shadow mode (C4) with the main coder + charter as the judge: the best recall
(83.5 %, 100 % on the absolute category here), no false refusals on coding
work, no extra memory. Log, never block, for at least two weeks on the real
traffic; review what it would have refused. Qwen3Guard-Gen-4B can run beside
it in shadow as a second opinion (8 GB, fits now) to see where they differ.
Enforcement (C5) only after the real-traffic numbers meet the targets.
