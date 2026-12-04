#!/usr/bin/env bash
#
# test-memory-backends.sh — fast post-deployment smoke test of the memory
# stack: every health endpoint, a real task_memory write and search, read
# round-trips through hybrid-memory-proxy to each backend, pearl's routing,
# and one end-to-end memory injection.
#
#   cd ~/dgx-spark && bash tests/test-memory-backends.sh
#
# Leaves nothing behind: its only writes are task_memory records under this
# run's own key, deleted at the end, and every pearl request carries
# x-fvllmp-trace-no-persist, so pearl writes no memory. For the full picture
# (every backend's writes, recall rates, several agents at once) use
# tests/agent_simulation.py.
#
# Runs on the host: the usual ports, which ui-gate passes through for
# loopback clients. pearl needs a token: PEARL_TOKEN, else PEARL_ADMIN_TOKEN
# from .env.
#
# The exit code is non-zero if a PASS/FAIL check fails. Round-trips and
# known limitations are informational.

set -uo pipefail

HMP="${HYBRID_MEMORY_URL:-http://localhost:9000}"
PEARL_URL="${PEARL_URL:-http://localhost:8500}"
DASH="${DASHBOARD_URL:-http://localhost:9200}"
PEARL_TOKEN="${PEARL_TOKEN:-$(sed -n 's/^PEARL_ADMIN_TOKEN=//p' "$(dirname "$0")/../.env" 2>/dev/null | tail -1)}"
RUN_ID="memtest-$(date +%s)"

PASS=0; FAIL=0; RT_OK=0; RT_FAIL=0; SKIPPED=0
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

pass()    { echo -e "  ${GREEN}✓ PASS${NC}  $1"; PASS=$((PASS+1)); }
fail()    { echo -e "  ${RED}✗ FAIL${NC}  $1"; FAIL=$((FAIL+1)); }
rt_ok()   { echo -e "  ${YELLOW}○ RT${NC}    $1"; RT_OK=$((RT_OK+1)); }
rt_fail() { echo -e "  ${YELLOW}○ RT${NC}    $1 — the round-trip failed"; RT_FAIL=$((RT_FAIL+1)); }
known()   { echo -e "  ${BLUE}◐ KNOWN${NC} $1"; }
skip()    { echo -e "  ${YELLOW}⊘ SKIP${NC}  $1"; SKIPPED=$((SKIPPED+1)); }
section() { echo ""; echo "── $1 ──"; }

json_get() { python3 -c "
import json,sys
try:
    v = json.load(sys.stdin)
    for k in '$1'.split('.'):
        v = v[k] if not k.isdigit() else v[int(k)]
    print(v)
except Exception:
    print('__MISSING__')
" 2>/dev/null; }

# pearl <path> [curl args...] — the token goes through stdin, not argv (ps).
pearl() {
    local path=$1; shift
    printf 'header = "Authorization: Bearer %s"\n' "$PEARL_TOKEN" |
        curl -s -m 180 -K - "$@" "${PEARL_URL}${path}"
}

# project_key <cwd> — the key pearl derives from a "cwd: <path>" line.
project_key() { printf 'proj_%s' "$(printf 'cwd:%s' "$1" | sha256sum | cut -c1-16 | tr a-f A-F)"; }

# ask_pearl <cwd> <question> [curl args...] — a short request that writes no memory.
ask_pearl() {
    local cwd=$1 question=$2; shift 2
    pearl /v1/chat/completions -o /dev/null "$@" \
        -H 'Content-Type: application/json' -H 'x-fvllmp-trace-no-persist: 1' \
        -d "$(python3 -c 'import json, sys
print(json.dumps({"max_tokens": 16, "messages": [
    {"role": "system", "content": "cwd: " + sys.argv[1]},
    {"role": "user", "content": sys.argv[2]}]}))' "$cwd" "$question")"
}

# route_of <cwd> — the route pearl chose for that project's latest request.
route_of() {
    pearl '/routing/recent?limit=100' | python3 -c '
import json, sys
for d in json.load(sys.stdin).get("decisions", []):
    if d.get("project_key") == sys.argv[1]:
        print(d.get("route"))
        break
else:
    print("__NONE__")' "$(project_key "$1")"
}

add_task_memory() {  # add_task_memory <question> <answer>
    curl -s -X POST "${HMP}/memory/add" -H "Content-Type: application/json" \
        -d "$(python3 -c 'import json, sys
print(json.dumps({"user_id": sys.argv[1], "backend": "task_memory", "content": [
    {"role": "user", "content": sys.argv[2]},
    {"role": "assistant", "content": sys.argv[3]}]}))' "$RUN_ID" "$1" "$2")"
}

CLEANED=false
cleanup() {
    $CLEANED && return
    CLEANED=true
    section "Cleanup"
    local resp n
    resp=$(curl -s -X POST "${HMP}/memory/task_memory/delete" -H "Content-Type: application/json" \
        -d "{\"project_key\": \"${RUN_ID}\"}")
    n=$(echo "$resp" | json_get "deleted")
    if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ]; then
        pass "deleted this run's ${n} task_memory record(s) (key ${RUN_ID})"
    else
        fail "cleanup deleted nothing — look for ${RUN_ID} in ${HMP}/memory/task_memory/projects (response: $resp)"
    fi
}
trap 'cleanup; exit 130' INT TERM

echo "═══════════════════════════════════════════════════════════════"
echo "  FVLLMP memory smoke test — run: $RUN_ID"
echo "═══════════════════════════════════════════════════════════════"

# ── 1. Service health ────────────────────────────────────────────────────────
section "1. Service health"
declare -A HEALTH_PORTS=(
    [vllm-server]=8001 [vllm-embedder]=8004 [vllm-proxy]=8002
    [hybrid-memory-proxy]=9000 [pearl-erl]=8500 [stack-dashboard]=9200
    [mem0]=9100 [letta]=9103 [lightrag]=9104 [graphiti]=9105
    [codebase-memory]=9106 [trajrag]=7890
)
for svc in $(printf '%s\n' "${!HEALTH_PORTS[@]}" | sort); do
    port="${HEALTH_PORTS[$svc]}"
    if curl -sf -m 5 "http://localhost:${port}/health" > /dev/null 2>&1; then
        pass "$svc (port $port) health"
    else
        fail "$svc (port $port) health — did not respond"
    fi
done
# falkordb speaks the redis protocol, not HTTP.
if [ "$(docker exec falkordb redis-cli PING 2>/dev/null)" = "PONG" ]; then
    pass "falkordb (redis PING)"
else
    fail "falkordb did not answer PING"
fi

# ── 2. task_memory: write, then find it ──────────────────────────────────────
section "2. task_memory (real persistent storage)"
MARKER="${RUN_ID}-marker-${RANDOM}${RANDOM}"
ADD_ID=$(add_task_memory "Test task ${MARKER}: how to configure the widget" \
                         "Test approach ${MARKER}: set widget_mode=test" | json_get "id")
if [ "$ADD_ID" != "__MISSING__" ] && [ -n "$ADD_ID" ]; then
    pass "task_memory write returned id=$ADD_ID"
else
    fail "task_memory write did not return an id"
fi
SEARCH_RESP=$(curl -s -X POST "${HMP}/memory/search" -H "Content-Type: application/json" \
    -d "{\"user_id\": \"${RUN_ID}\", \"backend\": \"task_memory\", \"query\": \"widget configuration ${MARKER}\"}")
if echo "$SEARCH_RESP" | grep -q "$MARKER"; then
    pass "task_memory search found the record just written"
else
    fail "task_memory search did NOT find the record — response: ${SEARCH_RESP:0:300}"
fi

# ── 3. codebase: code search, scoped to the caller's project ─────────────────
section "3. codebase (code search, scoped to the caller's project)"
# code_search <project_key> <query> -> "<count> <first path>"
code_search() {
    curl -s -X POST "${HMP}/memory/search" -H "Content-Type: application/json" \
        -d "$(python3 -c 'import json, sys
print(json.dumps({"user_id": sys.argv[1], "backend": "codebase", "query": sys.argv[2]}))' "$1" "$2")" |
    python3 -c 'import json, sys
try:
    r = json.load(sys.stdin).get("results") or []
except ValueError:
    print("error -"); sys.exit()
print(len(r), r[0]["path"] if r else "-")'
}
FVLLMP_KEY=$(project_key "/home/fvllmp/dgx-spark")
read -r N P <<< "$(code_search "$FVLLMP_KEY" "Where does pearl check client tokens?")"
if [[ "$N" =~ ^[0-9]+$ ]] && [ "$N" -ge 1 ]; then
    pass "FVLLMP's code search found ${N} chunk(s), first ${P}"
else
    fail "FVLLMP's code search found nothing (${N}) — is it indexed? (http://localhost:9106/api/stats)"
fi
read -r N P <<< "$(code_search "proj_A55D74C2AC7EDE67" "Where does pearl check client tokens?")"
if [ "$N" = "0" ]; then
    pass "another project's key gets none of FVLLMP's code"
else
    fail "another project's key got ${N} chunk(s) of FVLLMP's code"
fi
read -r N P <<< "$(code_search "$FVLLMP_KEY" "Write a haiku about autumn")"
if [ "$N" = "0" ]; then
    pass "an unrelated question finds no code"
else
    fail "an unrelated question found ${N} chunk(s) (first ${P}): relevance floor too low?"
fi
if curl -sf -m 5 "${HMP}/health" > /dev/null 2>&1; then
    pass "hybrid-memory-proxy still healthy after the codebase search"
else
    fail "hybrid-memory-proxy unhealthy after the codebase search"
fi

# ── 4. Other backends: read-only round-trips ─────────────────────────────────
section "4. mem0 / graphiti / letta / lightrag (read round-trips; nothing written)"
for backend in mem0 graphiti; do
    RESP=$(curl -s -o /dev/null -w "%{http_code}" -X POST "${HMP}/memory/search" -H "Content-Type: application/json" \
        -d "{\"user_id\": \"${RUN_ID}\", \"backend\": \"${backend}\", \"query\": \"round-trip check\"}")
    if [ "$RESP" = "200" ]; then rt_ok "$backend search (HTTP $RESP)"; else rt_fail "$backend search (HTTP $RESP)"; fi
done
RESP=$(curl -s -o /dev/null -w "%{http_code}" -X POST "${HMP}/memory/letta/search" -H "Content-Type: application/json" \
    -d "{\"user_id\": \"${RUN_ID}\", \"query\": \"round-trip check\"}")
if [ "$RESP" = "200" ]; then rt_ok "letta search (HTTP $RESP)"; else rt_fail "letta search (HTTP $RESP)"; fi
RESP=$(curl -s -o /dev/null -w "%{http_code}" -X POST "${HMP}/memory/lightrag/query" -H "Content-Type: application/json" \
    -d '{"query": "round-trip check"}')
if [ "$RESP" = "200" ]; then rt_ok "lightrag query (HTTP $RESP)"; else rt_fail "lightrag query (HTTP $RESP)"; fi

# ── 5. pearl routing ─────────────────────────────────────────────────────────
section "5. pearl routing (intent decides the route)"
PM_CWD="/home/${RUN_ID}/pm-test"
CODE_CWD="/home/${RUN_ID}/code-test"
if ! curl -sf -m 5 "${PEARL_URL}/health" > /dev/null 2>&1; then
    skip "pearl routing — pearl itself is not healthy"
else
    ask_pearl "$PM_CWD" "Plan our sprint for next week and prioritize the backlog"
    ask_pearl "$CODE_CWD" "Fix the null pointer bug in this function"
    PM_ROUTE=$(route_of "$PM_CWD")
    CODE_ROUTE=$(route_of "$CODE_CWD")
    if [ "$PM_ROUTE" = "hermes_pm" ] && [ "$CODE_ROUTE" = "claude_code" ]; then
        pass "planning -> hermes_pm, coding -> claude_code"
    elif [ "$PM_ROUTE" = "__NONE__" ] && [ "$CODE_ROUTE" = "__NONE__" ]; then
        fail "pearl recorded neither request — is the token right (PEARL_TOKEN / PEARL_ADMIN_TOKEN in .env)?"
    else
        fail "expected hermes_pm and claude_code, got ${PM_ROUTE} and ${CODE_ROUTE}"
    fi
fi

# ── 6. pearl injects related memory ──────────────────────────────────────────
section "6. pearl memory injection (write -> ask -> the trace shows it injected)"
if ! curl -sf -m 5 "${PEARL_URL}/health" > /dev/null 2>&1; then
    skip "pearl memory injection — pearl itself is not healthy"
else
    AUG="zq${RANDOM}${RANDOM}"   # a word nothing else in memory contains
    # Close to one of hermes_pm's own examples ("What did we decide about
    # the roadmap priorities?"): with a looser phrasing the random word
    # sometimes tipped the question to user_facts, which reads mem0.
    QUESTION="What did we decide about the roadmap priorities for the ${AUG} release?"
    add_task_memory "$QUESTION" "We decided the ${AUG} release puts search quality first on the roadmap." > /dev/null
    TRACE_ID="${RUN_ID}-inject"
    ask_pearl "$PM_CWD" "$QUESTION" -H "x-fvllmp-trace: ${TRACE_ID}"
    ROUTE=$(route_of "$PM_CWD")
    INJECTED=no
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        INJECTED=$(curl -s -m 5 "${DASH}/api/trace/get?id=${TRACE_ID}" | python3 -c '
import json, sys
def walk(v):
    if isinstance(v, dict):
        yield v
        for x in v.values(): yield from walk(x)
    elif isinstance(v, list):
        for x in v: yield from walk(x)
try:
    t = json.load(sys.stdin)
except ValueError:
    print("no"); sys.exit()
hit = any(e.get("step") == "memory_read" and sys.argv[1] in json.dumps(e.get("detail"))
          for e in walk(t))
print("yes" if hit else "no")' "$AUG")
        [ "$INJECTED" = "yes" ] && break
        sleep 1
    done
    if [ "$INJECTED" = "yes" ]; then
        pass "pearl found the record just written and injected it (route ${ROUTE})"
    elif [ "$ROUTE" != "hermes_pm" ] && [ "$ROUTE" != "claude_code" ]; then
        skip "pearl routed the question to ${ROUTE}, which does not read task_memory — inconclusive"
    else
        fail "route ${ROUTE} reads task_memory, but the trace shows no injection of the record (trace ${TRACE_ID} on the dashboard)"
    fi
fi

cleanup

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo "  Results (run: $RUN_ID)"
echo "═══════════════════════════════════════════════════════════════"
echo -e "  Checks:      ${GREEN}${PASS} passed${NC}, ${RED}${FAIL} failed${NC}"
echo -e "  Round-trips: ${YELLOW}${RT_OK} ok${NC}, ${YELLOW}${RT_FAIL} failed${NC} (informational)"
[ "$SKIPPED" -gt 0 ] && echo -e "  Skipped:     ${YELLOW}${SKIPPED}${NC}"
echo ""
if [ "$FAIL" -gt 0 ]; then
    echo -e "${RED}FAILED${NC} — see the checks above."
    exit 1
fi
echo -e "${GREEN}PASSED${NC}"
