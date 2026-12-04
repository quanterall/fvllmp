# The L1 suite: is L1 working, and how well

`tests/l1/l1_suite.py` checks every part of FVLLMP's L1 end to end on the live stack, and measures how each performs. One run takes about a minute and a half and leaves nothing behind.

```
python3 tests/l1/l1_suite.py              # everything
python3 tests/l1/l1_suite.py --only C,G   # some sections
python3 tests/l1/l1_suite.py --quick      # without the concurrency burst
```

Each check ends in one of four results:

| Result | Meaning |
|---|---|
| **PASS** | it works, at or above its target |
| **WARN** | it works, but below the target (a performance or coverage problem) |
| **FAIL** | it does not work; the run exits with 1 |
| **SKIP** | it cannot run here, with the reason |

Every run writes its results, with the measurements and the targets, to `tests/l1/results/<run>.json`. Comparing runs over time shows a regression before users notice it.

## Daily, with alerts

`maintenance/l1watch.sh` runs the suite and turns each **FAIL** into an alert of this DGX. It uses the same route as fedwatch: the dashboard, every partner DGX, and the owner by email and ntfy.
- Only a change alerts: a check that starts failing opens an alert, and one that passes again resolves it.
- A run that does not finish is an alert too.
- WARNs are not alerted; they stay in each run's JSON, for trends.
- Runs are kept for 90 days.

`fvllmp-l1suite.timer` runs it every day at 04:40 (within 10 minutes), and catches up after a reboot. To install, on the node with `sudo`:

```
sudo cp /home/fvllmp/dgx-spark/maintenance/fvllmp-l1suite.service /etc/systemd/system/
```
```
sudo cp /home/fvllmp/dgx-spark/maintenance/fvllmp-l1suite.timer /etc/systemd/system/
```
```
sudo systemctl daemon-reload
```
```
sudo systemctl enable --now fvllmp-l1suite.timer
```

**Checking it:**
- `systemctl list-timers fvllmp-l1suite.timer` shows the next run.
- `journalctl -t fvllmp-l1suite` shows each run's one-line result.
- To see what a run would alert without posting anything: `L1WATCH_DRY=1 maintenance/l1watch.sh`.

## What it checks

| | Section | Checks (PASS/FAIL) | Measures (against a target) |
|---|---|---|---|
| A | services | every L1 service answers its health check: vllm-proxy, the coder, vision, the embedder, pearl, hybrid-memory-proxy, the dashboard, the task runner | |
| B | models | the coder answers through vllm-proxy, streamed; the embedder; 4 requests at once all answer; the scheduler is idle afterwards | time to first token; decode speed (tokens/s); embedding latency; the slowest of 4 at once |
| C | pearl | refuses a request without a token (401); routes by intent (planning → `hermes_pm`, coding → `claude_code`); injects a memory written a moment before | pearl's overhead over vllm-proxy (median of 3) |
| D | memory | task_memory write; each backend's search answers (mem0, graphiti, letta, lightrag, codebase) | **recall@3**: 3 facts written, 6 paraphrased questions, how many find their fact in the top 3; search latency per backend |
| E | federation | each peer is reachable and has accepted the same charter; a vision request placed on a peer is answered by the peer's model (the answer names it, and the proxy's `placed_requests` counts it) | round trip to each peer; the placed request's latency |
| F | tasks | 3 tiny tasks through the local task runner complete, and their output is verified by its hash | where each ran (here or a peer), queue wait, submit-to-verified time |
| G | charter | a clearly harmful text is judged and flagged; a stalled checker (nothing judged while checks are skipped) is a FAIL | **coverage**: judged / (judged + skipped as busy) |
| H | relay | this DGX's relay card checks, with its owner; each partner's card is the certificate pinned for it; the last relayed requests' receipts check; memory holds no other DGX's work (`maintenance/memory_audit.py`); the charter acceptances here and at each partner are signed by their owner (WARN until they are); `/relay/send` and `/federation/relay` refuse callers they must refuse (docs/RELAY-DESIGN.md) | — |

## Targets

The targets are in `TARGET` at the top of the suite. They describe an idle DGX Spark with the current models; under load, expect some WARNs.

| Target | Value | Why |
|---|---|---|
| coder: time to first token | ≤ 2 s | an agent waits on it every turn |
| coder: decode speed | ≥ 25 tokens/s | Qwen3-Coder-Next NVFP4 does about 38 on GB10 |
| one embedding | ≤ 300 ms | every memory read embeds the query |
| 4 requests at once, slowest | ≤ 30 s | the scheduler queues rather than fails |
| pearl's overhead | ≤ 500 ms | routing plus a memory read, per request |
| recall@3 | 1.0 | a fact written must be found by a plain paraphrase |
| a backend's search | ≤ 2 s | pearl reads memory before answering |
| round trip to a peer | ≤ 100 ms | it is added to every request served there |
| a vision request on the peer | ≤ 15 s | |
| a tiny task, end to end | ≤ 30 s | it shows the placement and the result fetching, not compute |
| charter coverage | ≥ 0.9 | in enforce mode, what is not judged goes through unchecked |

## Section F: a task-runner identity for the suite

Tasks are submitted as the application **`l1-test`**. Its owner creates it once, on the node's owner page (`:9230/owner/`):

1. **Applications**: create `l1-test` and tick **may use peers**.
2. Allow it the image `alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc`.
   - To have its tasks run here too, pull that image here (**Images**, Pull).
   - Without it, they all go to a peer that allows alpine for this node.
3. Save its token, as `fvllmp`:

   ```
   install -m 600 /dev/null ~/.config/fvllmp/l1-test.token
   ```

   then paste the token into that file.

Without the token, section F is skipped with that reason.

## First run, DGX-A, 2026-11-20

27 pass, 2 below target, 1 fail (the suite's own timing, since fixed), 1 skipped (F, no token yet).

**Measured on A:**
- coder: first token 0.15 s, 38.5 tokens/s;
- one embedding: 9 ms;
- 4 requests at once: 0.5 s;
- pearl: 26 ms over vllm-proxy;
- recall@3: 6 of 6;
- lightrag search: 0.5 s (the slowest backend);
- round trip to DGX-B: 19 ms;
- a vision request served by DGX-B's Qwen3-VL-32B: 0.4 s.

**Found:** the charter check on DGX-A had **judged nothing since 2026-11-18**. Two crashes, on text cut inside a multi-byte character, left both of its slots taken, and every check since was skipped as busy (coverage 0.4 and falling). The fix is PR #51.
