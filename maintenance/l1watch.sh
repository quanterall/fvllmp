#!/usr/bin/env bash
# The L1 suite once a day (fvllmp-l1suite.timer), with alerts: each check
# that FAILs becomes an alert of this DGX, and each that recovers is closed
# (docs/L1-SUITE.md).
#
#   maintenance/l1watch.sh             run the suite, alert on change
#   L1WATCH_DRY=1 maintenance/l1watch.sh            print the alerts, post none
#   L1WATCH_RESULTS=<file> maintenance/l1watch.sh   use a finished run (tests)
#
# Alerts go where fedwatch's go (POST /alerts/local, vllm_federation_alerts):
# this DGX's dashboard, every partner DGX, and the owner by email and ntfy
# (maintenance/alert_notify.py). Only a change alerts: a check that starts
# failing opens one, a check that passes again resolves it. WARNs (below a
# target) are not alerted; they are in each run's JSON, for trends.
#
# Runs are kept in tests/l1/results/ for 90 days.
set -uo pipefail
cd "$(dirname "$0")/.."

PROXY=http://127.0.0.1:18002
STATE=${L1WATCH_STATE:-$HOME/.local/state/fvllmp/l1watch.json}
KEEP_DAYS=90
mkdir -p "$(dirname "$STATE")"

if [[ -n ${L1WATCH_RESULTS:-} ]]; then
    results=$L1WATCH_RESULTS
else
    mkdir -p tests/l1/results
    results=tests/l1/results/l1-$(date +%s).json
    timeout 1200 python3 tests/l1/l1_suite.py --json "$results" > /dev/null 2>&1
    rc=$?
    if [[ ! -s $results ]]; then
        # The suite itself did not finish: that is an alert too.
        printf '{"results": [{"section": "-", "check": "the L1 suite ran", "status": "FAIL", "detail": "exit %s, no results"}]}\n' "$rc" > "$results"
    fi
fi

post_alert() {   # post_alert open|resolved <text>
    local state=$1 text=$2 key
    key="l1suite:$(printf '%s' "$text" | sha1sum | cut -c1-12)"
    if [[ ${L1WATCH_DRY:-0} == 1 ]]; then
        echo "alert $state: $text"
        return
    fi
    curl -sf -m 10 -o /dev/null -X POST "$PROXY/alerts/local" -H 'content-type: application/json' \
        --data "$(T="$text" S="$state" K="$key" python3 -c 'import json, os; print(json.dumps({"type": "l1suite", "severity": "warning", "text": os.environ["T"], "key": os.environ["K"], "state": os.environ["S"]}))')" \
        || logger -t fvllmp-l1suite -p user.err -- "could not post the alert to vllm-proxy: $text"
}

# Each FAIL as one line: "<section> <check>: <detail>" keyed by section and check.
now=$(python3 - "$results" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
fails = {"%s %s" % (x["section"], x["check"]): x.get("detail", "")
         for x in r.get("results", []) if x.get("status") == "FAIL"}
print(json.dumps(fails))
PY
)
prev=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("fails", {})))' "$STATE" 2>/dev/null || echo '{}')

PREV="$prev" NOW="$now" python3 - <<'PY' | while IFS=$'\t' read -r state text; do post_alert "$state" "$text"; done
import json, os
prev, now = json.loads(os.environ["PREV"]), json.loads(os.environ["NOW"])
for k in sorted(set(now) - set(prev)):
    print("open\tL1 suite: %s fails%s" % (k, (": " + now[k]) if now[k] else ""))
for k in sorted(set(prev) - set(now)):
    print("resolved\tL1 suite: %s fails" % k)
PY

python3 - "$STATE" "$results" "$now" <<'PY'
import json, sys, time
state, results, now = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
r = json.load(open(results))
json.dump({"at": int(time.time()), "results": results, "fails": now, "counts": r.get("counts", {})},
          open(state, "w"), indent=2)
PY

[[ -z ${L1WATCH_RESULTS:-} ]] && find tests/l1/results -name 'l1-*.json' -mtime +$KEEP_DAYS -delete 2>/dev/null
logger -t fvllmp-l1suite -- "L1 suite: $(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])).get("counts",{}); print("%s pass, %s below target, %s fail, %s skipped" % (c.get("PASS","?"), c.get("WARN","?"), c.get("FAIL","?"), c.get("SKIP","?")))' "$results" 2>/dev/null) ($results)"
exit 0
