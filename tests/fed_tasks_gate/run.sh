#!/usr/bin/env bash
# End-to-end test of the federation task route with node-to-node trust
# (docs/TASKS-DESIGN.md): a throw-away gate (nginx:1.27-alpine, host network)
# built from the repository's own maps, the federation server (:8402 -> 18402)
# and the owner server (:9230 -> 19230), in front of the real fed_tasks
# release (on 28100 tasks, 28101 owner: beside a node's real runner on
# 18100/18101), with throw-away certificates for this
# node and one DGX member, and this node's task key. One task runs in a real
# container.
#
#   tests/fed_tasks_gate/run.sh            (from the repository root)
#
# Needs: docker (the host's; for nginx and the task), openssl, curl, python3,
# fed_tasks_otp built (rebar3 release), and ports 28100, 28101, 18402, 19230
# free.
set -euo pipefail
cd "$(dirname "$0")/../.."
# the application the test task is sent for (one in the node's tasks policy)
FED_APP=${FED_APP:-labapp}
IMAGE=${FED_TASKS_TEST_IMAGE:-alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc}
T=$(mktemp -d)
GATE=fedtasks-gate-test-$$
REL=fed_tasks_otp/_build/default/rel/fed_tasks/bin/fed_tasks
fail=0
pass() { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; fail=1; }
#% Its own Erlang node name: a node's real runner already holds "fed_tasks".
rel() { RELX_CONFIG_PATH=$T/sys.config VMARGS_PATH=$T/vm.args RELX_OUT_FILE_PATH=$T "$REL" "$@"; }
cleanup() { docker rm -f "$GATE" >/dev/null 2>&1 || true; rel stop >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT

# ── certificates, tokens, this node's task key ─────────────────────────────
mkdir -p "$T/fedtls/peers" "$T/gate/servers" "$T/state"
cert() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=$1" \
             -keyout "$T/$1.key" -out "$T/$1.crt" 2>/dev/null; }
fp1() { openssl x509 -in "$1" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f'; }
cert node; cert dgx-b; cert intruder
cp "$T/node.crt" "$T/node.key" "$T/fedtls/"
cp "$T/dgx-b.crt" "$T/fedtls/peers/"; cat "$T/dgx-b.crt" > "$T/fedtls/trusted.pem"
echo "$(fp1 "$T/dgx-b.crt") dgx-b;" > "$T/fedtls/cert-members.map"
MTOK=$(openssl rand -hex 32)
echo "\"$MTOK\" dgx-b;" > "$T/gate/federation-token-dgx-b.map"
KEY=$(openssl rand -hex 32)
printf '%s' "$KEY" > "$T/node-key"
printf 'proxy_set_header X-Fed-Tasks-Key "%s";\n' "$KEY" > "$T/gate/fed-tasks-key.inc"
# the gate's logins: an operator and a guest (as ui_gate_password.sh writes them)
cat > "$T/gate/secret.conf" <<'EOF'
map $cookie_fvllmp_gate $fvllmp_user { default ""; "opsecret" fvllmp; "guestsecret" b-agents; }
map $remote_user $fvllmp_cookie_value { default ""; }
map "$server_port:$fvllmp_user" $fvllmp_cookie_ok { default 0; "~^[0-9]+:fvllmp$" 1; "8002:b-agents" 1; }
EOF
echo '"fvllmp" 1;' > "$T/gate/operator.map"
touch "$T/gate/htpasswd"
cp ui_gate/locations.inc "$T/gate/"
chmod -R a+rX "$T/fedtls" "$T/gate"

# ── the gate: the repository's maps and the two servers, on spare ports ────
{
    echo 'worker_processes 1; pid /tmp/nginx.pid; error_log /dev/stderr warn;'
    echo 'events { worker_connections 64; }'
    echo 'http { access_log off; map_hash_bucket_size 128; absolute_redirect off;'
    echo 'include /etc/nginx/gate/secret.conf;'
    sed -n '/geo \$fvllmp_loopback/,/^    map \$http_upgrade/p' ui_gate/nginx.conf | sed '$d'
    sed 's/listen 8402 ssl; listen \[::\]:8402 ssl;/listen 18402 ssl;/' ui_gate/servers/federation-tls.conf.off
    sed -n '/# ── Federation tasks: the node owner/,/^}/p' ui_gate/servers/stack.conf \
        | sed 's/listen 9230; listen \[::\]:9230;/listen 19230;/'
    echo '}'
} | sed 's#127\.0\.0\.1:18100#127.0.0.1:28100#g; s#127\.0\.0\.1:18101#127.0.0.1:28101#g' > "$T/nginx.conf"
docker run -d --name "$GATE" --network host \
    -v "$T/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$T/fedtls:/etc/nginx/fedtls:ro" -v "$T/gate:/etc/nginx/gate:ro" \
    nginx:1.27-alpine >/dev/null
sleep 2
docker exec "$GATE" nginx -t >/dev/null 2>&1 && pass "the gate config loads" || { bad "the gate config loads"; docker logs "$GATE" 2>&1 | tail -3; exit 1; }

# ── the runner: the real release; it accepts tasks from the member dgx-b ───
cat > "$T/sys.config" <<EOF
[{fed_tasks, [{listen_ip, {127,0,0,1}}, {port, 28100}, {owner_port, 28101}, {state_dir, "$T/state"},
              {policy_file, "$T/policy.json"}, {docker, ["docker"]}, {node_name, "gate-test"},
              {key_file, "$T/node-key"}, {charter_url, undefined}, {forward_url, "http://127.0.0.1:1/none"}]},
 {kernel, [{logger_level, warning}]}].
EOF
cat > "$T/policy.json" <<EOF
{"max_concurrent": 1, "keep_free_gb": 0,
 "peers": {"dgx-b": {"accept": true, "images": ["$IMAGE"], "max_concurrent": 1, "max_cpus": 1, "max_ram_gb": 1,
                     "max_disk_gb": 1, "max_seconds": 60, "max_upload_gb": 0.01}}}
EOF
printf -- '-sname fed_tasks_gatetest_%s\n-setcookie gatetest\n-kernel inet_dist_use_interface {127,0,0,1}\n' $$ > "$T/vm.args"
rel daemon
for _ in $(seq 1 40); do curl -s -m 1 -o /dev/null http://127.0.0.1:28100/ga4gh/tes/v1/service-info && break; sleep 0.25; done

G=https://127.0.0.1:18402
O=http://127.0.0.1:19230
peer() {  # peer <cert-name> <member token> curl-args...
    local who=$1 tok=$2; shift 2
    curl -sk -m 30 ${who:+--cert "$T/$who.crt" --key "$T/$who.key"} ${tok:+-H "x-proxy-auth: $tok"} "$@"
}
code() { peer "$@" -o /dev/null -w '%{http_code}'; }

# ── who gets in where, on the federation port ──────────────────────────────
INFO=$(peer dgx-b "$MTOK" $G/ga4gh/tes/v1/service-info)
python3 -c 'import json,sys;f=json.loads(sys.argv[1])["fvllmp"];assert f["accepting"] and f["images"]' "$INFO" \
    && pass "a member reads its terms (service-info)" || bad "a member reads its terms ($INFO)"
[[ $(code dgx-b "" $G/ga4gh/tes/v1/tasks) == 403 ]] && pass "a member without its token is refused" || bad "a member without its token is refused"
[[ $(code dgx-b "$(openssl rand -hex 32)" $G/ga4gh/tes/v1/tasks) == 403 ]] && pass "a member with a wrong token is refused" || bad "a member with a wrong token is refused"
[[ $(code intruder "$MTOK" $G/ga4gh/tes/v1/tasks) == 400 ]] && pass "an unpinned certificate is refused at the handshake" || bad "an unpinned certificate is refused at the handshake"
[[ $(code "" "$MTOK" $G/ga4gh/tes/v1/tasks) == 400 ]] && pass "no certificate, no entry" || bad "no certificate, no entry"

# ── data and a task from the member ────────────────────────────────────────
printf 'reference data\n' > "$T/ref.txt"
H=$(sha256sum "$T/ref.txt" | cut -d' ' -f1)
[[ $(code dgx-b "$MTOK" -X PUT --data-binary @"$T/ref.txt" $G/fed/data/sha256/$H) == 201 ]] && pass "a member uploads data" || bad "a member uploads data"
BODY=$(python3 -c '
import json, sys
print(json.dumps({"name": "gate e2e", "description": "count the lines of a reference file",
  "inputs": [{"path": "/work/in/ref.txt", "url": "sha256:" + sys.argv[2]}],
  "outputs": [{"path": "/work/out/n.txt"}], "resources": {"cpu_cores": 1, "ram_gb": 1, "disk_gb": 1},
  "executors": [{"image": sys.argv[1], "command": ["sh", "-c", "wc -l < /work/in/ref.txt > /work/out/n.txt"]}]}))' "$IMAGE" "$H")
# x-fed-member and x-fed-tasks-key from the caller are replaced by the gate
ID=$(peer dgx-b "$MTOK" -H 'content-type: application/json' -H 'x-fed-member: someone-else' -H 'x-fed-tasks-key: forged' \
        -H "x-fed-app: $FED_APP" -d "$BODY" $G/ga4gh/tes/v1/tasks | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')
for _ in $(seq 1 120); do
    ST=$(peer dgx-b "$MTOK" "$G/ga4gh/tes/v1/tasks/$ID" | python3 -c 'import json,sys;print(json.load(sys.stdin)["state"])')
    case $ST in COMPLETE|EXECUTOR_ERROR|SYSTEM_ERROR|CANCELED) break;; esac; sleep 0.5
done
[[ $ST == COMPLETE ]] && pass "a member's task runs (as dgx-b, despite the forged headers)" || bad "a member's task runs ($ST)"
OUT=$(peer dgx-b "$MTOK" "$G/ga4gh/tes/v1/tasks/$ID?view=FULL" | python3 -c 'import json,sys;print(json.load(sys.stdin)["logs"][0]["outputs"][0]["url"][7:])')
[[ $(peer dgx-b "$MTOK" $G/fed/data/sha256/$OUT | tr -d ' \n') == 1 ]] && pass "its output comes back by hash" || bad "its output comes back by hash"
[[ $(peer dgx-b "$MTOK" -H 'range: bytes=10-' $G/fed/data/sha256/$H) == "data" ]] && pass "range download" || bad "range download"
U=$(peer dgx-b "$MTOK" $G/fed/usage)
python3 -c 'import json,sys;d=json.loads(sys.argv[1]);assert d["source"]["member"]=="dgx-b" and d["charged_tasks"]>=1' "$U" \
    && pass "the member reads its usage" || bad "the member reads its usage ($U)"

# ── the owner port ─────────────────────────────────────────────────────────
oc() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@"; }
S=$(curl -s -m 10 -b fvllmp_gate=opsecret $O/owner/api/state)
python3 -c 'import json,sys;d=json.loads(sys.argv[1]);t=d["tasks"][0];assert t["source"]["member"]=="dgx-b" and t["source"]["app"]==sys.argv[2]' "$S" "$FED_APP" \
    && pass "the operator sees the task, from dgx-b for $FED_APP" || bad "the operator sees the task ($S)"
[[ $(oc -b fvllmp_gate=opsecret $O/owner/) == 200 ]] && pass "the operator gets the page" || bad "the operator gets the page"
[[ $(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -b fvllmp_gate=opsecret $O/) == "302 http://127.0.0.1:19230/owner/" || \
   $(curl -s -m 5 -o /dev/null -w '%{redirect_url}' -b fvllmp_gate=opsecret $O/) == */owner/ ]] \
    && pass "after the login, / goes to the page" || bad "after the login, / goes to the page"
[[ $(oc -b fvllmp_gate=guestsecret $O/owner/api/state) == 403 ]] && pass "a guest login is refused" || bad "a guest login is refused"
[[ $(oc $O/owner/api/state) == 403 ]] && pass "loopback without the operator's login is refused" || bad "loopback without the operator's login is refused"
[[ $(oc -b fvllmp_gate=opsecret -X PUT -H 'content-type: application/json' -d '{}' $O/owner/api/policy) == 403 ]] \
    && pass "a change without x-requested-with is refused (CSRF)" || bad "a change without x-requested-with is refused"
# pause dgx-b from the owner's controls: its next task is refused
P=$(python3 -c 'import json,sys;p=json.load(open(sys.argv[1]));p["peers"]["dgx-b"]["accept"]=False;print(json.dumps(p))' "$T/policy.json")
[[ $(oc -b fvllmp_gate=opsecret -X PUT -H 'x-requested-with: fvllmp' -H 'content-type: application/json' -d "$P" $O/owner/api/policy) == 200 ]] \
    && [[ $(code dgx-b "$MTOK" -H 'content-type: application/json' -d "$BODY" $G/ga4gh/tes/v1/tasks) == 403 ]] \
    && pass "the operator pauses dgx-b; its next task is refused" || bad "the operator pauses dgx-b"

# ── without the gate's key file, the runner trusts nobody through it ───────
rm -f "$T/gate/fed-tasks-key.inc"
docker exec "$GATE" nginx -s reload >/dev/null 2>&1; sleep 2
[[ $(code dgx-b "$MTOK" $G/ga4gh/tes/v1/tasks) == 401 ]] && pass "no key file: the runner refuses the member" || bad "no key file: the runner refuses the member"
[[ $(oc -b fvllmp_gate=opsecret $O/owner/api/state) == 403 ]] && pass "no key file: the owner page refuses" || bad "no key file: the owner page refuses"

echo
[[ $fail == 0 ]] && echo "ALL PASSED" || { echo "SOME FAILED"; exit 1; }
