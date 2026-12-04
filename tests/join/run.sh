#!/usr/bin/env bash
# maintenance/join.sh, end to end: two nodes (lab-a, lab-b) in scratch
# directories, each with its own certificate and its owner's charter
# acceptance, join each other with card / accept / finish. Then the checks a
# careless or hostile exchange must fail.
#
#   tests/join/run.sh
#
# Nothing on this host is touched: FVLLMP_NO_RELOAD=1 keeps federation.sh
# and join.sh from reloading or restarting the real gate and vllm-proxy.
# The owner's typed answers go through script(1), which gives them a terminal.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d)
SERVERS=()
trap 'kill "${SERVERS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
export FVLLMP_NO_RELOAD=1 PAGER=cat
pass=0 fail=0
ok()  { echo "  ok   $*"; pass=$((pass + 1)); }
bad() { echo "  FAIL $*"; fail=$((fail + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
refuses() { local what=$1; shift; if "$@" >/dev/null 2>&1; then bad "$what"; else ok "$what"; fi; }

# as_owner <node> <typed input> <command...>: in a terminal, with typed answers.
as_owner() {
    local node=$1 input=$2; shift 2
    local cmd; printf -v cmd '%q ' "$@"
    ( cd "$T/$node" && printf '%b' "$input" | script -qec "JOIN_OUT=$T/$node/out OWNER_KEY=$T/$node/owner.key $cmd" /dev/null )
}

node() {   # make a node: name, host
    local d=$T/$1
    mkdir -p "$d/maintenance" "$d/ui_gate/servers" "$d/vllm_proxy_otp/federation" "$d/docs" "$d/out"
    cp "$REPO/maintenance/federation.sh" "$REPO/maintenance/join.sh" "$REPO/maintenance/charter_chain.py" \
       "$REPO/maintenance/release.sh" "$REPO/maintenance/fetch_release.sh" "$REPO/maintenance/owner.sh" "$d/maintenance/"
    cp -r "$REPO/docs/charter" "$d/docs/"
    cp "$REPO/ui_gate/servers/federation-tls.conf.off" "$d/ui_gate/servers/"
    printf 'FEDERATION_NAME=%s\nFVLLMP_HOST=%s\n' "$1" "$2" > "$d/.env"
    ( cd "$d" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
    local h; h=$(cd "$d" && maintenance/federation.sh charter show 2>/dev/null | sed -n 's/^version .*, hash //p')
    "$REPO/tests/charter_accept_chain.sh" "$d" "Owner of $1"
    serve_release "$1" "$h"
}

# Each node passes the federation on (MANIFEST.md principle 8): a small
# release, endorsed by its owner, served over HTTPS on a local port.
serve_release() {   # node, charter hash
    local d=$T/$1 r=$T/$1/rels/fvllmp-test-$1
    mkdir -p "$r" "$d/tests/l1/results" "$d/srv"
    echo "an image of $1" > "$r/image.tar.zst"; cp "$REPO/maintenance/release.sh" "$r/"
    printf '{"fvllmp_release": 1, "version": "fvllmp-test-%s", "commit": "%s", "charter_hash": "%s"}\n' \
        "$1" "$(printf c%.0s {1..40})" "$2" > "$r/RELEASE.json"
    ( cd "$r" && sha256sum image.tar.zst release.sh RELEASE.json > SHA256SUMS )
    printf '{"counts": {"PASS": 30, "FAIL": 0}, "results": [%s]}\n' \
        "$(printf '{"section": "%s", "status": "PASS"},' A B C D E F | sed 's/,$//'),{\"section\": \"G\", \"status\": \"PASS\"}" > "$d/tests/l1/results/l1-1.json"
    # with an owner key, endorsing is signed with it: its passphrase too
    local pw=""; [[ -f $d/owner.key ]] && pw="pw-${1#lab-}-1\n"
    as_owner "$1" "endorse\n$pw" maintenance/release.sh endorse "$r" >/dev/null 2>&1
    ( cd "$d" && FVLLMP_RELEASES_DIR=$d/rels maintenance/release.sh serve "$r" ) >/dev/null 2>&1
    ln -sfn "$d/rels" "$d/srv/release"
    local port; port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    python3 - "$d/srv" "$port" "$d/vllm_proxy_otp/federation/tls/node.crt" "$d/vllm_proxy_otp/federation/tls/node.key" \
        >/dev/null 2>&1 <<'PY' &
import functools, http.server, ssl, sys
root, port, crt, key = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
h = functools.partial(http.server.SimpleHTTPRequestHandler, directory=root)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), h)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(crt, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY
    SERVERS+=($!)
    eval "PORT_${1//-/_}=$port PID_${1//-/_}=$!"
    echo "FVLLMP_RELEASE_URL=https://127.0.0.1:$port/release/current" >> "$d/.env"
    for _ in $(seq 1 30); do curl -fsSk -o /dev/null "https://127.0.0.1:$port/release/current/RELEASE.json" 2>/dev/null && break; sleep 0.2; done
}
fp8() { openssl x509 -in "$T/$1/vllm_proxy_otp/federation/tls/node.crt" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f' | cut -c1-20; }
peer_token() { sed -n "s/.*name => <<\"$2\">>.*token => <<\"\([0-9a-f]*\)\">>.*/\1/p" "$T/$1/vllm_proxy_otp/federation/peers.config"; }
member_hash() { sed -n "s/.*name => <<\"$2\">>, token_sha256 => <<\"\([0-9a-f]*\)\">>.*/\1/p" "$T/$1/vllm_proxy_otp/federation/members.config"; }

echo "join.sh: two nodes"
node lab-a 10.60.0.1
node lab-b 10.60.0.2
check "lab-a: charter accepted by its owner" ls "$T"/lab-a/vllm_proxy_otp/federation/charter/accepted/
check "lab-b: charter accepted by its owner" ls "$T"/lab-b/vllm_proxy_otp/federation/charter/accepted/

echo "card: refused without an owner key (no owner takes part without signing the charter)"
refuses "lab-b makes no card yet" bash -c "cd '$T/lab-b' && JOIN_OUT=out maintenance/join.sh card"

echo "the owners' keys"
for n in lab-a lab-b; do
    pw=pw-${n#lab-}-1
    as_owner $n "$pw\n$pw\n$pw\n$pw\n" maintenance/owner.sh init "Owner ${n#lab-}" >/dev/null 2>&1
    check "$n has an owner key and a binding" test -f "$T/$n/owner.key" -a -f "$T/$n/vllm_proxy_otp/federation/owner/owner.json"
    # it accepted the charter before its owner key: its owner signs those
    # acceptances now (federation.sh charter owner-sign), so its card carries them.
    for f in "$T"/$n/vllm_proxy_otp/federation/charter/accepted/*.json; do
        as_owner $n "$pw\n" maintenance/federation.sh charter owner-sign "$(basename "$f" .json)" >/dev/null 2>&1
    done
    check "$n's acceptances are signed by its owner now" bash -c "cd '$T/$n' && maintenance/federation.sh charter verify | grep -c 'signed by the node and by its owner' | grep -qv '^0$'"
done

echo "card"
for n in lab-a lab-b; do ( cd "$T/$n" && JOIN_OUT=out maintenance/join.sh card ) >/dev/null 2>&1; done
check "both cards written" test -f "$T/lab-a/out/lab-a.card.json" -a -f "$T/lab-b/out/lab-b.card.json"
refuses "a card holds no secret (no token, no key)" grep -qiE 'PRIVATE KEY|token' "$T/lab-a/out/lab-a.card.json"

echo "accept: what must be refused"
A=$T/lab-a/out/lab-a.card.json B=$T/lab-b/out/lab-b.card.json
refuses "a wrong fingerprint typed" as_owner lab-a "00000000\n" maintenance/join.sh accept "$B"
refuses "only the first 8 characters typed, though right (32 bits: too few)" as_owner lab-a "$(fp8 lab-b | cut -c1-8)\n" maintenance/join.sh accept "$B"
check  "  ... and nothing changed" test ! -e "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt"
python3 -c "import json,sys;c=json.load(open(sys.argv[1]));c['charter']['accepted_by']='Someone Else';json.dump(c,open(sys.argv[2],'w'))" "$B" "$T/forged.json"
refuses "a card whose charter acceptance was altered" as_owner lab-a "$(fp8 lab-b)\n" maintenance/join.sh accept "$T/forged.json"
python3 -c "import json,sys;c=json.load(open(sys.argv[1]));c['charter']['charter_hash']='0'*64;json.dump(c,open(sys.argv[2],'w'))" "$B" "$T/otherver.json"
refuses "a card for another charter version" as_owner lab-a "$(fp8 lab-b)\n" maintenance/join.sh accept "$T/otherver.json"
python3 -c "import json,sys;c=json.load(open(sys.argv[1]));a=json.load(open(sys.argv[2]));c['cert']=a['cert'];json.dump(c,open(sys.argv[3],'w'))" "$B" "$A" "$T/swapped.json"
refuses "a card with another node's certificate" as_owner lab-a "$(fp8 lab-b)\n" maintenance/join.sh accept "$T/swapped.json"
python3 -c "import json,sys;c=json.load(open(sys.argv[1]));c['owner']['owner']='Someone Else';json.dump(c,open(sys.argv[2],'w'))" "$A" "$T/badbinding.json"
refuses "a card whose owner binding was altered" as_owner lab-b "$(fp8 lab-a)\n" maintenance/join.sh accept "$T/badbinding.json"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$T/stranger.key" 2>/dev/null
python3 - "$A" "$T/forged-owner.json" "$T/stranger.key" <<'PY'
import base64, json, subprocess, sys
c = json.load(open(sys.argv[1])); r = c["charter"]
msg = "fvllmp-charter-owner|%s|%s|%s|%s" % (r["charter_hash"], r["node"], r["accepted_at"], r["accepted_by"])
r["owner_signature"] = base64.b64encode(subprocess.run(["openssl", "dgst", "-sha256", "-sign", sys.argv[3]],
                                                        input=msg.encode(), capture_output=True).stdout).decode()
json.dump(c, open(sys.argv[2], "w"))
PY
check "lab-a's card carries its owner's signature of the charter" bash -c "grep -q owner_signature '$A'"
refuses "a card whose charter acceptance carries another key's owner signature" as_owner lab-b "$(fp8 lab-a)\n" maintenance/join.sh accept "$T/forged-owner.json"
refuses "accept outside a terminal" bash -c "cd '$T/lab-a' && echo $(fp8 lab-b) | JOIN_OUT=out maintenance/join.sh accept '$B'"

echo "passing the federation on"
check "lab-a serves a release it endorsed" curl -fsSk -o /dev/null "https://127.0.0.1:$PORT_lab_a/release/current/endorsements/lab-a.json"
check "fetch.sh gets lab-a's release and checks it" bash -c "cd '$T' && bash '$T/lab-a/rels/fetch.sh' 'https://127.0.0.1:$PORT_lab_a' '$T/fetched' 2>&1 | grep -q 'endorsed by lab-a'"
echo "tampered" >> "$T/lab-a/rels/fvllmp-test-lab-a/image.tar.zst"
refuses "fetch.sh stops on a file changed on the server" bash "$T/lab-a/rels/fetch.sh" "https://127.0.0.1:$PORT_lab_a" "$T/fetched2"
sed -i '$d' "$T/lab-a/rels/fvllmp-test-lab-a/image.tar.zst"
kill "$PID_lab_b"
refuses "accept: a node that serves no endorsed release" as_owner lab-a "$(fp8 lab-b)\n" maintenance/join.sh accept "$B"
check  "  ... and nothing changed" test ! -e "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt"
serve_release lab-b "$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$REPO/docs/charter'))")" 
( cd "$T/lab-b" && JOIN_OUT=out maintenance/join.sh card ) >/dev/null 2>&1

echo "accept: the owner's consent (lab-a has an owner key)"
refuses "accept with the right fingerprint but a wrong passphrase" as_owner lab-a "$(fp8 lab-b)\nnot-the-pass\n" maintenance/join.sh accept "$B"
check  "  ... and nothing changed" test ! -e "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt"
INS=$( cd "$T/lab-a" && FVLLMP_AT=2026-11-21T12:00:00Z maintenance/join.sh inspect "$B" 2>/dev/null )
check "inspect: what to decide, without changing anything" bash -c "python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d[\"node\"]==\"lab-b\" and d[\"message\"].startswith(\"fvllmp-join-accept|lab-a|lab-b|\")' '$INS' && test ! -e '$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt'"

echo "accept, both ways"
as_owner lab-a "$(fp8 lab-b)\npw-a-1\n" maintenance/join.sh accept "$B" >/dev/null 2>&1
as_owner lab-b "$(fp8 lab-a)\npw-b-1\n" maintenance/join.sh accept "$A" >/dev/null 2>&1
RA=$T/lab-a/out/lab-a-to-lab-b.reply.json RB=$T/lab-b/out/lab-b-to-lab-a.reply.json
check "both replies written" test -f "$RA" -a -f "$RB"
check "lab-a trusts lab-b's certificate" test -f "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt"
check "lab-b pinned lab-a's owner key" test -f "$T/lab-b/vllm_proxy_otp/federation/tls/peers/lab-a.owner.json"
check "lab-a pinned lab-b's owner key" test -f "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.owner.json"
check "lab-a's gate serves :8402 now" test -f "$T/lab-a/ui_gate/servers/federation-tls.conf"
refuses "a reply shows no token in clear" grep -qE '"[0-9a-f]{64}"' "$RA"

echo "finish: what must be refused"
refuses "a reply meant for another node" bash -c "cd '$T/lab-a' && maintenance/join.sh finish '$RA'"
python3 -c "import json,sys;r=json.load(open(sys.argv[1]));r['signature']=r['signature'][::-1];json.dump(r,open(sys.argv[2],'w'))" "$RB" "$T/badsig.json"
refuses "a reply with a broken signature" bash -c "cd '$T/lab-a' && maintenance/join.sh finish '$T/badsig.json'"

echo "finish, both ways"
( cd "$T/lab-a" && maintenance/join.sh finish "$RB" ) >/dev/null 2>&1
( cd "$T/lab-b" && maintenance/join.sh finish "$RA" ) >/dev/null 2>&1
check "lab-a has lab-b as a peer at https://10.60.0.2:8402" grep -q 'name => <<"lab-b">>, url => <<"https://10.60.0.2:8402">>' "$T/lab-a/vllm_proxy_otp/federation/peers.config"
check "lab-b has lab-a as a peer at https://10.60.0.1:8402" grep -q 'name => <<"lab-a">>, url => <<"https://10.60.0.1:8402">>' "$T/lab-b/vllm_proxy_otp/federation/peers.config"
check "lab-a pins lab-b's certificate" grep -q 'cert => <<"tls/peers/lab-b.crt">>' "$T/lab-a/vllm_proxy_otp/federation/peers.config"
ta=$(peer_token lab-a lab-b) tb=$(peer_token lab-b lab-a)
check "lab-a's token for lab-b is the one lab-b issued" test "$(printf %s "$ta" | sha256sum | cut -d' ' -f1)" = "$(member_hash lab-b lab-a)"
check "lab-b's token for lab-a is the one lab-a issued" test "$(printf %s "$tb" | sha256sum | cut -d' ' -f1)" = "$(member_hash lab-a lab-b)"
check "the federation is on, on both" grep -q 'federation_enabled, true' "$T/lab-a/vllm_proxy_otp/federation/local.config" "$T/lab-b/vllm_proxy_otp/federation/local.config"
check "status lists lab-b on lab-a" bash -c "cd '$T/lab-a' && maintenance/join.sh status | grep -q 'lab-b .*trusted:yes member:yes peer:yes'"

echo "collecting partners' endorsements"
RA_REL=$T/lab-a/rels/fvllmp-test-lab-a
# lab-b endorses lab-a's release (the same one: a copy), and serves it.
rm -rf "$T/lab-b/rels/fvllmp-test-lab-a"; cp -r "$RA_REL" "$T/lab-b/rels/fvllmp-test-lab-a"; rm -f "$T/lab-b/rels/fvllmp-test-lab-a/endorsements/"*
as_owner lab-b "endorse\npw-b-1\n" maintenance/release.sh endorse "$T/lab-b/rels/fvllmp-test-lab-a" >/dev/null 2>&1
( cd "$T/lab-b" && FVLLMP_RELEASES_DIR=$T/lab-b/rels maintenance/release.sh serve "$T/lab-b/rels/fvllmp-test-lab-a" ) >/dev/null 2>&1
( cd "$T/lab-a" && FVLLMP_RELEASES_DIR=$T/lab-a/rels FVLLMP_NO_RELOAD=1 maintenance/release.sh collect "$RA_REL" ) >/dev/null 2>&1
check "collect: lab-a now holds lab-b's endorsement of its release" test -f "$RA_REL/endorsements/lab-b.json"
check "  ... and it verifies, beside lab-a's own" bash -c "bash '$REPO/maintenance/release.sh' verify '$RA_REL' | grep -q '2 valid endorsement'"
check "  ... and lab-a serves it" curl -fsSk -o /dev/null "https://127.0.0.1:$PORT_lab_a/release/current/endorsements/lab-b.json"

echo "pinning an owner key by hand (owner.sh pin, for a node joined before owner keys): its checks"
OB=$T/lab-b/vllm_proxy_otp/federation/owner/owner.json
OBFP=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['owner_sha256'][:20])" "$OB")
refuses "pin: a wrong fingerprint read out" as_owner lab-a "00000000\n" maintenance/owner.sh pin lab-b "$OB"
python3 -c "import json,sys;b=json.load(open(sys.argv[1]));b['node']='lab-a';json.dump(b,open(sys.argv[2],'w'))" "$OB" "$T/ob-other.json"
refuses "pin: a binding for another node" as_owner lab-a "$OBFP\n" maintenance/owner.sh pin lab-b "$T/ob-other.json"
as_owner lab-a "$OBFP\npw-a-1\n" maintenance/owner.sh pin lab-b "$OB" >/dev/null 2>&1
check "pin: lab-a has lab-b's owner key pinned" test -f "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.owner.json"

echo "a key change (lab-a)"
TA=$T/lab-a/vllm_proxy_otp/federation/tls TB=$T/lab-b/vllm_proxy_otp/federation/tls
fpf() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f'; }
OLDA=$(fpf "$TA/node.crt")
as_owner lab-a "pw-a-1\n" maintenance/join.sh rotate >/dev/null 2>&1
ST=$T/lab-a/out/lab-a.rotation.json
check "rotate writes a statement" test -f "$ST"
refuses "the statement holds no private key" grep -q "PRIVATE KEY" "$ST"
NEWA=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['new_cert_sha256'])" "$ST")
# forged: the same change, signed by a key that is not lab-a's
openssl ecparam -name prime256v1 -genkey -noout -out "$T/evil.key" 2>/dev/null
python3 - "$ST" "$T/forged-rot.json" "$T/evil.key" <<'PY'
import json, subprocess, sys, base64
st = json.load(open(sys.argv[1]))
msg = "fvllmp-key-rotation|%s|%s|%s|%s" % (st["node"], st["old_cert_sha256"], st["new_cert_sha256"], st["at"])
sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", sys.argv[3]], input=msg.encode(), capture_output=True).stdout
st["signature"] = base64.b64encode(sig).decode()
json.dump(st, open(sys.argv[2], "w"))
PY
refuses "a key change not signed by the pinned key" as_owner lab-b "${NEWA:0:20}\n" maintenance/join.sh rotate-accept "$T/forged-rot.json"
refuses "a key change with a wrong fingerprint read out" as_owner lab-b "00000000\n" maintenance/join.sh rotate-accept "$ST"
python3 -c "import json,sys;s=json.load(open(sys.argv[1]));s.pop('owner_signature',None);json.dump(s,open(sys.argv[2],'w'))" "$ST" "$T/noowner-rot.json"
refuses "a key change signed by the node key alone (owner key pinned)" as_owner lab-b "${NEWA:0:20}\\n" maintenance/join.sh rotate-accept "$T/noowner-rot.json"
check  "  ... and nothing changed" test ! -e "$TB/peers/lab-a.next.crt"
python3 -c "import json,sys;s=json.load(open(sys.argv[1]));s['old_cert_sha256']='0'*64;json.dump(s,open(sys.argv[2],'w'))" "$ST" "$T/otherold.json"
refuses "a key change about another certificate" as_owner lab-b "${NEWA:0:20}\n" maintenance/join.sh rotate-accept "$T/otherold.json"
as_owner lab-b "${NEWA:0:20}\npw-b-1\n" maintenance/join.sh rotate-accept "$ST" >/dev/null 2>&1
check "lab-b trusts lab-a's new certificate beside the old one" test -f "$TB/peers/lab-a.next.crt" -a -f "$TB/peers/lab-a.crt"
check "lab-b's gate maps both certificates to lab-a" test "$(grep -c ' lab-a;' "$TB/cert-members.map")" = 2
refuses "rotate-finish with a wrong passphrase" as_owner lab-a "yes\nnot-the-pass\n" maintenance/join.sh rotate-finish
check  "  ... and lab-a keeps its key" test "$(fpf "$TA/node.crt")" = "$OLDA"
as_owner lab-a "yes\npw-a-1\n" maintenance/join.sh rotate-finish >/dev/null 2>&1
check "lab-a uses its new key" test "$(fpf "$TA/node.crt")" = "$NEWA"
check "lab-a's charter acceptance verifies with its new key" bash -c "cd '$T/lab-a' && maintenance/federation.sh charter verify | grep -q ': ok'"
check "lab-a's re-signed acceptance verifies with the next certificate lab-b holds" python3 - "$T/lab-a/vllm_proxy_otp/federation/charter/accepted" "$TB/peers/lab-a.next.crt" <<'PY'
import json, subprocess, sys, base64, glob, tempfile
f = glob.glob(sys.argv[1] + "/*.json")[0]; r = json.load(open(f))
msg = "fvllmp-charter-accept|%s|%s|%s|%s|%s" % (r["charter_hash"], r["node"], r["accepted_at"], r["cert_sha256"], r["accepted_by"])
pub = subprocess.run(["openssl", "x509", "-in", sys.argv[2], "-pubkey", "-noout"], capture_output=True).stdout
with tempfile.NamedTemporaryFile() as k, tempfile.NamedTemporaryFile() as s:
    k.write(pub); k.flush(); s.write(base64.b64decode(r["signature"])); s.flush()
    sys.exit(subprocess.run(["openssl", "dgst", "-sha256", "-verify", k.name, "-signature", s.name], input=msg.encode(), capture_output=True).returncode)
PY
( cd "$T/lab-b" && maintenance/join.sh rotate-done lab-a ) >/dev/null 2>&1
check "after rotate-done: lab-a's new certificate is the only one lab-b trusts for it" \
    test "$(fpf "$TB/peers/lab-a.crt")" = "$NEWA" -a ! -e "$TB/peers/lab-a.next.crt"
check "  ... and lab-b's gate maps one certificate to lab-a" test "$(grep -c ' lab-a;' "$TB/cert-members.map")" = 1
check "the old key is kept, retired, on lab-a" bash -c "ls '$TA'/node.key.retired-* >/dev/null"
refuses "the old key no longer matches lab-a's certificate" test "$(fpf "$TA/node.crt")" = "$OLDA"

echo "leave"
as_owner lab-a "lab-b\n" maintenance/join.sh leave lab-b >/dev/null 2>&1
refuses "lab-a no longer has lab-b as a peer" grep -q 'lab-b' "$T/lab-a/vllm_proxy_otp/federation/peers.config"
refuses "lab-a no longer has lab-b as a member" grep -q 'lab-b' "$T/lab-a/vllm_proxy_otp/federation/members.config"
check "lab-a no longer trusts lab-b's certificate" test ! -e "$T/lab-a/vllm_proxy_otp/federation/tls/peers/lab-b.crt"

echo
echo "join.sh: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
