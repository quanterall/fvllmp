#!/usr/bin/env bash
# Federation and vision watchdog (every 15 minutes, fvllmp-fedwatch.timer).
#
# Why: 2026-10-12 DGX-B's models stopped and for six days nobody knew —
# DGX-A quietly ran everything itself and every image request failed,
# because the vision model is placed on DGX-B only. The dashboard showed
# "unreachable"; nobody was looking.
#
# Each run:
#   1. every peer in vllm-proxy's /federation: available | busy | unreachable;
#   2. every model /routing/targets places on a peer ("peer:<name>"): lost
#      while that peer is unreachable — there is no local copy;
#   3. about once an hour, while the vision model's peer answers, a real
#      document through pearl (maintenance/vision.sh test): reachable is
#      not the same as able to read.
#
# It alerts on a change only (down, and recovered), and reminds every 6
# hours while something stays down:
#   - always: the journal (journalctl -t fvllmp-fedwatch), priority warning;
#   - the state file, for the dashboard: $STATE_DIR/fedwatch.json;
#   - each PROBLEM / RESOLVED as an alert of this DGX (POST /alerts/local:
#     vllm_federation_alerts), which reaches the dashboard, every partner
#     DGX and the owner (email, ntfy: maintenance/alert_notify.py).
#
#   4. each peer over SSH (2026-10-30, after a second silent outage of 12
#      days): which FVLLMP services on it are stopped, its mode
#      (maintenance/peer_mode.sh: fvllmp, or comfyui when its memory is lent
#      to image work on purpose), and whether it runs older stack code than
#      origin's main for what it runs (vllm_proxy_otp, ui_gate, compose);
#   5. a peer in mode fvllmp whose models have been stopped for
#      RESTART_AFTER seconds: maintenance/peer_mode.sh start, in the
#      background, one service at a time and only with the memory free.
#      A peer in mode comfyui is never started; it is reported as such.
#
# What it never does: restart anything on this DGX, or a peer someone put
# in ComfyUI mode.
#
#   maintenance/fedwatch.sh            one check, alert on change
#   maintenance/fedwatch.sh --status   print the last state
set -uo pipefail
cd "$(dirname "$0")/.."

PROXY=${FEDWATCH_PROXY:-http://127.0.0.1:18002}
STATE_DIR=${FEDWATCH_STATE_DIR:-$HOME/.local/state/fvllmp}
STATE=$STATE_DIR/fedwatch.json
PROBE_EVERY=${FEDWATCH_PROBE_EVERY:-3300}    # seconds between vision reads
REMIND_EVERY=${FEDWATCH_REMIND_EVERY:-21600} # seconds between reminders
RESTART_AFTER=${FEDWATCH_RESTART_AFTER:-1800} # a peer's models stopped this long: start them
PEERS=${FEDWATCH_PEERS:-}    # name=SSH host, space-separated (FEDWATCH_PEERS in .env)
HOST=$(hostname -s)

mkdir -p "$STATE_DIR"
[[ "${1:-}" == "--status" ]] && { cat "$STATE" 2>/dev/null || echo "no check has run yet"; exit 0; }

get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }

notify() {
    local msg="$1"
    logger -t fvllmp-fedwatch -p user.warning -- "$msg"
    echo "$msg"
}

# A problem found here becomes an alert of this DGX (vllm_federation_alerts):
# its own inbox and dashboard, every partner DGX, and the owner by email and
# ntfy (maintenance/alert_notify.py). No outside service (the Telegram
# delivery that stood here was dropped on 2026-11-01, by the owner's choice).
post_alert() {   # post_alert open|resolved <problem text>
    local state=$1 text=$2 key
    key="fedwatch:$(printf '%s' "$text" | sha1sum | cut -c1-12)"
    curl -sf -m 10 -o /dev/null -X POST "$PROXY/alerts/local" -H 'content-type: application/json' \
        --data "$(T="$text" S="$state" K="$key" python3 -c 'import json, os; print(json.dumps({"type": "fedwatch", "severity": "warning", "text": os.environ["T"], "key": os.environ["K"], "state": os.environ["S"]}))')" \
        || logger -t fvllmp-fedwatch -p user.err -- "could not post the alert to vllm-proxy: $text"
}

fed=$(curl -sf -m 10 "$PROXY/federation")
targets=$(curl -sf -m 10 "$PROXY/routing/targets")
if [[ -z "$fed" || -z "$targets" ]]; then
    problems='["vllm-proxy on this DGX does not answer /federation"]'
    probe=null
else
    # Problems, one sentence each, from the proxy's own view.
    problems=$(FED="$fed" TARGETS="$targets" python3 - <<'EOF'
import json, os
fed = json.loads(os.environ["FED"])
targets = json.loads(os.environ["TARGETS"]).get("targets", [])
out = []
if fed.get("enabled"):
    down = {p["name"] for p in fed.get("peers", []) if p.get("status") == "unreachable"}
    for name in sorted(down):
        out.append(f"peer {name} unreachable: no overflow to it")
    # Each model a reachable peer serves (its model_health, vllm_model_health):
    # its server may answer while a model behind it does not.
    for p in fed.get("peers", []):
        if p["name"] in down:
            continue
        for model, healthy in sorted((p.get("models") or {}).items()):
            if healthy is False:
                out.append(f"model {model} down on {p['name']}: its server answers, the model does not")
    for t in targets:
        ep = t.get("endpoint", "")
        if ep.startswith("peer:") and ep[5:] in down:
            out.append(f"model {t['model']} unavailable: placed on {ep[5:]} only")
print(json.dumps(out))
EOF
)
    # The vision read: only while its peer answers (else 2. already says
    # it is lost), and at most every PROBE_EVERY seconds.
    vision_peer=$(TARGETS="$targets" python3 -c '
import json, os
for t in json.loads(os.environ["TARGETS"]).get("targets", []):
    if "VL" in t["model"] and t["endpoint"].startswith("peer:"): print(t["endpoint"][5:])')
    last_probe=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("probe_at",0))' "$STATE" 2>/dev/null || echo 0)
    probe=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("probe")))' "$STATE" 2>/dev/null || echo null)
    now=$(date +%s)
    if ! grep -q "model Qwen2.5-VL" <<<"$problems" && (( now - last_probe >= PROBE_EVERY )); then
        if out=$(timeout 240 maintenance/vision.sh test 2>&1) && grep -q '^PASS' <<<"$out"; then
            probe='"pass"'
        elif grep -q 'Set PEARL_TOKEN' <<<"$out"; then
            probe='"skipped: no PEARL_TEST_TOKEN in .env"'
        else
            probe='"fail"'
        fi
        last_probe=$now
    fi
    if [[ "$probe" == '"fail"' ]]; then
        problems=$(PROBLEMS="$problems" python3 -c '
import json, os; p = json.loads(os.environ["PROBLEMS"])
p.append("vision test failed: the model answers but did not read the test invoice (maintenance/vision.sh test)")
print(json.dumps(p))')
    fi
fi

# 4–5. The peers themselves.
peer_stopped_since=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("peer_stopped_since",{})))' "$STATE" 2>/dev/null || echo '{}')
git fetch -q origin main 2>/dev/null || true
for entry in $PEERS; do
    name=${entry%%=*} host=${entry#*=}
    info=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" '
        echo "mode $(cat ~/.local/state/fvllmp/mode 2>/dev/null || echo fvllmp)"
        echo "head $(git -C ~/dgx-spark rev-parse HEAD 2>/dev/null)"
        for s in vllm-proxy vllm-server vllm-server-vision vllm-embedder; do
            echo "svc $s $(docker inspect -f "{{.State.Status}}" $s 2>/dev/null || echo missing)"
        done' 2>/dev/null) || { problems=$(P="$problems" N="$name" python3 -c 'import json,os; p=json.loads(os.environ["P"]); p.append(os.environ["N"] + ": no SSH answer (the host itself may be down)"); print(json.dumps(p))'); continue; }
    pmode=$(sed -n 's/^mode //p' <<<"$info")
    phead=$(sed -n 's/^head //p' <<<"$info")
    stopped=$(awk '$1=="svc" && $3!="running" {print $2}' <<<"$info" | paste -sd, -)
    extra=()
    if [[ "$pmode" == comfyui ]]; then
        extra+=("$name is in ComfyUI mode: its models are down on purpose (maintenance/peer_mode.sh fvllmp brings them back)")
    elif [[ -n "$stopped" ]]; then
        extra+=("$name: stopped: $stopped")
        first=$(N="$name" S="$peer_stopped_since" python3 -c 'import json,os; print(json.loads(os.environ["S"]).get(os.environ["N"],0))')
        (( first == 0 )) && first=$(date +%s)
        peer_stopped_since=$(N="$name" S="$peer_stopped_since" F="$first" python3 -c 'import json,os; d=json.loads(os.environ["S"]); d[os.environ["N"]]=int(os.environ["F"]); print(json.dumps(d))')
        if (( $(date +%s) - first >= RESTART_AFTER )); then
            lock=$STATE_DIR/peer_start-$name.lock
            if flock -n "$lock" true; then
                notify "federation RESTARTING $name: its models have been stopped for $(( ($(date +%s) - first) / 60 )) min in mode fvllmp ($stopped); log: $STATE_DIR/peer_start-$name.log"
                setsid nohup flock -n "$lock" maintenance/peer_mode.sh start "$host" >> "$STATE_DIR/peer_start-$name.log" 2>&1 < /dev/null &
            fi
        fi
    fi
    if [[ -z "$stopped" || "$pmode" == comfyui ]]; then
        peer_stopped_since=$(N="$name" S="$peer_stopped_since" python3 -c 'import json,os; d=json.loads(os.environ["S"]); d.pop(os.environ["N"],None); print(json.dumps(d))')
    fi
    if [[ -n "$phead" ]] && git cat-file -e "$phead" 2>/dev/null; then
        behind=$(git log --oneline "$phead..origin/main" -- vllm_proxy_otp ui_gate docker-compose.yml 2>/dev/null | wc -l)
        (( behind > 0 )) && extra+=("$name runs stack ${phead:0:7}, $behind commits behind origin's main for what it runs (maintenance/peer_update.sh update)")
    elif [[ -n "$phead" ]]; then
        extra+=("$name runs stack ${phead:0:7}, a commit this DGX does not have")
    fi
    for e in "${extra[@]}"; do
        problems=$(P="$problems" E="$e" python3 -c 'import json,os; p=json.loads(os.environ["P"]); p.append(os.environ["E"]); print(json.dumps(p))')
    done
done

# 6. The credit ledger (vllm_federation_ledger): each side's count of the
#    same work must agree. A request that ends between two polls can show a
#    difference for a few seconds, so only a difference with the same peer in
#    two runs in a row (15 min apart) is a problem.
ledger_prev=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("ledger_diff",{})))' "$STATE" 2>/dev/null || echo '{}')
ledger=$(curl -sf -m 10 "$PROXY/federation/ledger" || echo '{}')
read -r ledger_diff ledger_problems < <(LEDGER="$ledger" PREV="$ledger_prev" python3 -c '
import json, os
led, prev = json.loads(os.environ["LEDGER"] or "{}"), json.loads(os.environ["PREV"])
now, out = {}, []
for p in led.get("peers", []):
    d = p.get("difference")
    if d and (d.get("given") or d.get("received")):
        now[p["peer"]] = d
        if p["peer"] in prev:
            name, g, r = p["peer"], d["given"], d["received"]
            out.append(f"ledger with {name} disagrees: given {g:+d}, received {r:+d} credits (GET :8002/federation/ledger)")
print(json.dumps(now, separators=(",", ":")), json.dumps(out, separators=(",", ":")))')
ledger_diff=${ledger_diff:-"{}"}
problems=$(P="$problems" L="${ledger_problems:-[]}" python3 -c 'import json,os; print(json.dumps(json.loads(os.environ["P"]) + json.loads(os.environ["L"])))')

# Compare with the last run; alert on change, remind while down.
prev=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("problems",[])))' "$STATE" 2>/dev/null || echo '[]')
reminded=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("reminded_at",0))' "$STATE" 2>/dev/null || echo 0)
since=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("since",0))' "$STATE" 2>/dev/null || echo 0)
now=$(date +%s)

msgs=$(PREV="$prev" NOW="$problems" python3 -c '
import json, os
prev, now = set(json.loads(os.environ["PREV"])), json.loads(os.environ["NOW"])
for p in now:
    if p not in prev: print("PROBLEM: " + p)
for p in sorted(prev - set(now)): print("RESOLVED: " + p)')

if [[ -n "$msgs" ]]; then
    while IFS= read -r m; do
        notify "federation $m"
        case "$m" in
            "PROBLEM: "*)  post_alert open "${m#PROBLEM: }" ;;
            "RESOLVED: "*) post_alert resolved "${m#RESOLVED: }" ;;
        esac
    done <<<"$msgs"
    reminded=$now
    [[ "$problems" != "[]" && "$prev" == "[]" ]] && since=$now
elif [[ "$problems" != "[]" ]] && (( now - reminded >= REMIND_EVERY )); then
    hours=$(( (now - since) / 3600 ))
    notify "federation PROBLEM for ${hours} h: $(python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])))' "$problems")"
    reminded=$now
fi
[[ "$problems" == "[]" ]] && since=0

python3 - "$STATE" "$problems" "$now" "$since" "$reminded" "${last_probe:-0}" "${probe:-null}" "$peer_stopped_since" "$ledger_diff" <<'EOF'
import json, sys, os
path, problems, now, since, reminded, probe_at, probe, stopped, ledger_diff = sys.argv[1:]
state = {"checked_at": int(now), "ok": json.loads(problems) == [], "problems": json.loads(problems),
         "since": int(since), "reminded_at": int(reminded), "probe_at": int(probe_at), "probe": json.loads(probe),
         "peer_stopped_since": json.loads(stopped), "ledger_diff": json.loads(ledger_diff)}
tmp = path + ".new"
json.dump(state, open(tmp, "w"), indent=1)
os.replace(tmp, path)
EOF
