#!/usr/bin/env bash
# owner_agent end to end: the owner's dashboard API on a node in a scratch
# directory, driven by a "browser" (node, with the page's own owner-crypto.js):
# the gate's key, owner key made in the browser, an endorsement signed there.
#
#   tests/owner_agent/run.sh
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d)
AGENT=""; SERVERS=()
trap '[[ -n $AGENT ]] && kill $AGENT 2>/dev/null; kill "${SERVERS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
export FVLLMP_NO_RELOAD=1 PAGER=cat FVLLMP_PROXY_URL=http://127.0.0.1:9   # no vllm-proxy in the sandbox

N=$T/node
mkdir -p "$N/maintenance" "$N/ui_gate/servers" "$N/vllm_proxy_otp/federation" "$N/docs" "$N/tests/l1/results" "$T/rels" "$T/cfg"
cp "$REPO"/maintenance/{federation.sh,charter_chain.py,release.sh,fetch_release.sh,owner.sh,join.sh} "$N/maintenance/"
cp -r "$REPO/docs/charter" "$N/docs/"; cp "$REPO"/ui_gate/servers/{federation-tls.conf.off,release-share.conf.off} "$N/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-o\nFVLLMP_HOST=10.60.0.11\n' > "$N/.env"
( cd "$N" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
H1=$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$REPO/docs/charter'))")
"$REPO/tests/charter_accept_chain.sh" "$N" "Owner O"
printf '{"counts": {"PASS": 30, "FAIL": 0}, "results": [%s]}\n' "$(printf '{"section": "%s"},' A B C D E F | sed 's/,$//'),{\"section\": \"G\"}" > "$N/tests/l1/results/l1-1.json"
R=$T/rels/fvllmp-test-o; mkdir -p "$R"; echo "an image" > "$R/image.tar.zst"; cp "$REPO/maintenance/release.sh" "$R/"
printf '{"fvllmp_release": 1, "version": "fvllmp-test-o", "commit": "%s", "charter_hash": "%s"}\n' "$(printf d%.0s {1..40})" "$H1" > "$R/RELEASE.json"
( cd "$R" && sha256sum image.tar.zst release.sh RELEASE.json > SHA256SUMS )
openssl rand -hex 32 > "$T/cfg/agent.key"

( cd "$REPO/owner_agent_otp" && rebar3 compile >/dev/null 2>&1 )
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
erl -noshell -pa "$REPO"/owner_agent_otp/_build/default/lib/*/ebin -eval "
  application:load(owner_agent),
  [application:set_env(owner_agent, K, V) || {K, V} <- [{port, $PORT}, {repo, \"$N\"}, {releases_dir, \"$T/rels\"},
      {owner_key, \"$T/cfg/owner.key\"}, {key_file, \"$T/cfg/agent.key\"}]],
  {ok, _} = application:ensure_all_started(owner_agent)." >"$T/agent.log" 2>&1 &
AGENT=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.2; done

node --input-type=module - "$REPO" "$PORT" "$(cat "$T/cfg/agent.key")" "$T" <<'JS'
import { readFileSync, existsSync } from "node:fs";
const [repo, port, key, T] = process.argv.slice(2);
eval(readFileSync(repo + "/owner_agent_otp/priv/owner-crypto.js", "utf8"));
const OC = globalThis.FvllmpOwnerCrypto, base = `http://127.0.0.1:${port}/api/`;
let pass = 0, fail = 0;
const ok = (what, c) => { console.log(`  ${c ? "ok  " : "FAIL"} ${what}`); c ? pass++ : fail++; };
const call = async (path, body, hdr = {}) => {
  const h = {"x-owner-agent-key": key, ...hdr};
  const opt = body === undefined ? {headers: h} : {method: "POST", headers: {"content-type": "application/json", "x-requested-with": "fvllmp", ...h}, body: JSON.stringify(body)};
  const r = await fetch(base + path, opt); return {code: r.status, j: await r.json().catch(() => ({}))};
};

console.log("owner_agent: who may call");
ok("no gate key: refused", (await fetch(base + "state")).status === 403);
ok("a wrong gate key: refused", (await call("state", undefined, {"x-owner-agent-key": "x".repeat(64)})).code === 403);
ok("a POST without x-requested-with: refused",
   (await fetch(base + "release/serve", {method: "POST", headers: {"x-owner-agent-key": key, "content-type": "application/json"}, body: "{}"})).status === 403);
let s = (await call("state")).j;
ok("state: the node, no owner key yet, the release, a whole L1 run", s.node === "lab-o" && s.owner === null && s.releases.length === 1 && s.l1.whole);

console.log("owner_agent: the owner key, made in the browser");
const k = await OC.newKey("a long passphrase 1");
const sk = await OC.loadKey(k.pem, "a long passphrase 1");
ok("adopt: a signature that does not match is refused",
   (await call("owner/adopt", {name: "Owner O", pem: k.pem, pub_pem: k.pubPem, signature: await OC.sign(sk, "something else")})).code === 422);
let r = await call("owner/adopt", {name: "Owner O", pem: k.pem, pub_pem: k.pubPem, signature: await OC.sign(sk, `fvllmp-owner|lab-o|Owner O|${k.fingerprint}`)});
ok("adopt: the browser's key is the node's owner key", r.code === 200 && existsSync(T + "/cfg/owner.key"));
s = (await call("state")).j;
ok("state: the owner and the key", s.owner && s.owner.owner === "Owner O" && s.owner_key === true);
const enc = (await call("owner/key")).j.pem;
ok("the key the node hands out is encrypted", /ENCRYPTED PRIVATE KEY/.test(enc));
let wrong = false; try { await OC.loadKey(enc, "not the passphrase"); } catch (e) { wrong = true; }
ok("  ... and opens only with the passphrase", wrong && !!(await OC.loadKey(enc, "a long passphrase 1")));

console.log("owner_agent: endorse, serve, verify");
ok("serve before endorsing: refused", (await call("release/serve", {release: "fvllmp-test-o"})).code === 422);
const m = (await call("release/message", {release: "fvllmp-test-o"})).j;
ok("message: what to sign, and its time", /^fvllmp-release\|fvllmp-test-o\|/.test(m.message) && !!m.at);
const other = await OC.loadKey(await (await OC.newKey("another passphrase")).pem, "another passphrase");
ok("endorse with a signature by another key: refused",
   (await call("release/endorse", {release: "fvllmp-test-o", at: m.at, signature: await OC.sign(other, m.message)})).code === 422);
ok("endorse with the owner's browser signature",
   (await call("release/endorse", {release: "fvllmp-test-o", at: m.at, signature: await OC.sign(sk, m.message)})).code === 200);
s = (await call("state")).j;
ok("state: endorsed by this node, with its owner", s.releases[0].endorsed_by_me && s.releases[0].endorsements[0].owner === "Owner O");
ok("serve", (await call("release/serve", {release: "fvllmp-test-o"})).code === 200 && existsSync(T + "/rels/current"));
const v = (await call("release/verify?release=fvllmp-test-o")).j;
ok("verify: checks, naming the owner", v.ok && /owner Owner O/.test(v.output));
ok("a release name outside the releases: refused", (await call("release/serve", {release: "../node"})).code === 400);

console.log(`\nowner_agent (owner key, releases): ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS
rc1=$?

# ── joining through the dashboard: a second node, lab-p ──────────────────────
https_serve() {   # dir-with-release/ symlink, cert, key -> port
    local port; port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    python3 - "$1" "$port" "$2" "$3" >/dev/null 2>&1 <<'PY' &
import functools, http.server, ssl, sys
root, port, crt, key = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(http.server.SimpleHTTPRequestHandler, directory=root))
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(crt, key); srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY
    SERVERS+=($!); echo "$port"
}
mkdir -p "$T/srv-o"; ln -s "$T/rels" "$T/srv-o/release"
PO=$(https_serve "$T/srv-o" "$N/vllm_proxy_otp/federation/tls/node.crt" "$N/vllm_proxy_otp/federation/tls/node.key")
echo "FVLLMP_RELEASE_URL=https://127.0.0.1:$PO/release/current" >> "$N/.env"
P=$T/peer; mkdir -p "$P/maintenance" "$P/ui_gate/servers" "$P/vllm_proxy_otp/federation" "$P/docs" "$P/tests/l1/results" "$P/rels" "$P/srv" "$P/out"
cp "$REPO"/maintenance/{federation.sh,charter_chain.py,release.sh,fetch_release.sh,owner.sh,join.sh} "$P/maintenance/"
cp -r "$REPO/docs/charter" "$P/docs/"; cp "$REPO"/ui_gate/servers/{federation-tls.conf.off,release-share.conf.off} "$P/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-p\nFVLLMP_HOST=10.60.0.12\n' > "$P/.env"
( cd "$P" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
"$REPO/tests/charter_accept_chain.sh" "$P" "Owner P"
cp "$N/tests/l1/results/l1-1.json" "$P/tests/l1/results/"
cp -r "$R" "$P/rels/fvllmp-test-o"; rm -rf "$P/rels/fvllmp-test-o/endorsements" "$P/rels/fvllmp-test-o/index.json"
( cd "$P" && printf 'endorse\n' | script -qec "maintenance/release.sh endorse $P/rels/fvllmp-test-o" /dev/null ) >/dev/null 2>&1
( cd "$P" && FVLLMP_RELEASES_DIR=$P/rels maintenance/release.sh serve "$P/rels/fvllmp-test-o" ) >/dev/null 2>&1
ln -s "$P/rels" "$P/srv/release"
PP=$(https_serve "$P/srv" "$P/vllm_proxy_otp/federation/tls/node.crt" "$P/vllm_proxy_otp/federation/tls/node.key")
echo "FVLLMP_RELEASE_URL=https://127.0.0.1:$PP/release/current" >> "$P/.env"
for _ in $(seq 1 30); do curl -fsSk -o /dev/null "https://127.0.0.1:$PP/release/current/RELEASE.json" 2>/dev/null && curl -fsSk -o /dev/null "https://127.0.0.1:$PO/release/current/RELEASE.json" 2>/dev/null && break; sleep 0.2; done
( cd "$P" && printf 'pw-p-1\npw-p-1\npw-p-1\npw-p-1\n' | script -qec "OWNER_KEY=$P/owner.key maintenance/owner.sh init 'Owner P'" /dev/null ) >/dev/null 2>&1
# P accepted the charter before its owner key: its owner signs those
# acceptances now; no card without them (join.sh, since 2026-11-21).
for f in "$P"/vllm_proxy_otp/federation/charter/accepted/*.json; do
    ( cd "$P" && printf 'pw-p-1\n' | script -qec "OWNER_KEY=$P/owner.key maintenance/federation.sh charter owner-sign $(basename "$f" .json)" /dev/null ) >/dev/null 2>&1
done
( cd "$P" && JOIN_OUT=$P/out maintenance/join.sh card ) >/dev/null 2>&1
PFP=$(openssl x509 -in "$P/vllm_proxy_otp/federation/tls/node.crt" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f')

node --input-type=module - "$REPO" "$PORT" "$(cat "$T/cfg/agent.key")" "$T" "$P" "$PFP" <<'JS'
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
const [repo, port, key, T, P, PFP] = process.argv.slice(2);
eval(readFileSync(repo + "/owner_agent_otp/priv/owner-crypto.js", "utf8"));
const OC = globalThis.FvllmpOwnerCrypto, base = `http://127.0.0.1:${port}/api/`;
let pass = 0, fail = 0;
const ok = (what, c) => { console.log(`  ${c ? "ok  " : "FAIL"} ${what}`); c ? pass++ : fail++; };
const call = async (path, body) => {
  const h = {"x-owner-agent-key": key};
  const opt = body === undefined ? {headers: h} : {method: "POST", headers: {"content-type": "application/json", "x-requested-with": "fvllmp", ...h}, body: JSON.stringify(body)};
  const r = await fetch(base + path, opt); return {code: r.status, j: await r.json().catch(() => ({}))};
};
const sk = await OC.loadKey((await call("owner/key")).j.pem, "a long passphrase 1");
const otherKey = await OC.loadKey((await OC.newKey("some other passphrase")).pem, "some other passphrase");

console.log("owner_agent: joining a partner from the dashboard");
// lab-o accepted the charter before its owner key (the sandbox accepted, then
// made the key): the owner signs those acceptances in the browser (the Owner
// page's Step 4). No card without them (join.sh, since 2026-11-21).
const sh = (cmd) => execFileSync("bash", ["-c", cmd]).toString();
let c = (await call("charter")).j;
ok("acceptances made before the owner key are listed to sign", (c.unsigned || []).length >= 1);
ok("my card, before they are signed: refused", !(await call("join/card")).j.card);
const u = c.unsigned[0].hash;
const om = (await call("charter/owner-sign-message", {hash: u})).j;
ok("owner-sign: what the owner signs", /^fvllmp-charter-owner\|[0-9a-f]{64}\|lab-o\|/.test(om.message || ""));
ok("owner-sign with another key: refused", (await call("charter/owner-sign", {hash: u, signature: await OC.sign(otherKey, om.message)})).code === 422);
ok("owner-sign with the owner's key", (await call("charter/owner-sign", {hash: u, signature: await OC.sign(sk, om.message)})).code === 200);
ok("  ... the record carries it, and verify says so",
   !!JSON.parse(readFileSync(T + `/node/vllm_proxy_otp/federation/charter/accepted/${u}.json`, "utf8")).owner_signature
   && /signed by the node and by its owner/.test(sh(`cd '${T}/node' && maintenance/federation.sh charter verify 2>&1 || true`)));
for (const x of (await call("charter")).j.unsigned)
  await call("charter/owner-sign", {hash: x.hash, signature: await OC.sign(sk, (await call("charter/owner-sign-message", {hash: x.hash})).j.message)});
ok("all signed: nothing left to sign", (await call("charter")).j.unsigned.length === 0);
const mine = (await call("join/card")).j;
ok("my card: carries the owner binding, and the fingerprint to read out", mine.card && mine.card.owner && /^[0-9a-f]{4}( [0-9a-f]{4}){15}$/.test(mine.fingerprint));
writeFileSync(T + "/lab-o.card.json", JSON.stringify(mine.card));
const theirs = JSON.parse(readFileSync(P + "/out/lab-p.card.json", "utf8"));
const d = (await call("join/inspect", {card: theirs})).j;
ok("inspect: their node, their fingerprint, what to sign; nothing changed", d.node === "lab-p" && d.cert_sha256 === PFP && /^fvllmp-join-accept\|lab-o\|lab-p\|/.test(d.message)
   && !existsSync(T + "/node/vllm_proxy_otp/federation/tls/peers/lab-p.crt"));
ok("accept with a wrong fingerprint typed: refused",
   (await call("join/accept", {card: theirs, at: d.at, typed: "00000000", signature: await OC.sign(sk, d.message)})).code === 422);
ok("accept signed by another key: refused",
   (await call("join/accept", {card: theirs, at: d.at, typed: PFP.slice(0, 20), signature: await OC.sign(otherKey, d.message)})).code === 422);
ok("  ... and nothing changed", !existsSync(T + "/node/vllm_proxy_otp/federation/tls/peers/lab-p.crt"));
const a = await call("join/accept", {card: theirs, at: d.at, typed: PFP.slice(0, 20), signature: await OC.sign(sk, d.message)});
ok("accept with the owner's consent: the reply for the partner", a.code === 200 && a.j.reply && a.j.reply.to === "lab-p");
writeFileSync(T + "/lab-o-to-lab-p.reply.json", JSON.stringify(a.j.reply));
// lab-p's owner accepts lab-o's card on the command line, and makes the reply for lab-o
const ofp = execFileSync("openssl", ["x509", "-in", T + "/node/vllm_proxy_otp/federation/tls/node.crt", "-noout", "-fingerprint", "-sha256"]).toString().split("=")[1].replace(/:/g, "").trim().toLowerCase();
execFileSync("bash", ["-c", `cd '${P}' && printf '%s\\npw-p-1\\n' '${ofp.slice(0, 20)}' | script -qec "JOIN_OUT=${P}/out OWNER_KEY=${P}/owner.key maintenance/join.sh accept ${T}/lab-o.card.json" /dev/null >/dev/null 2>&1; true`]);
const back = JSON.parse(readFileSync(P + "/out/lab-p-to-lab-o.reply.json", "utf8"));
ok("finish with the partner's reply", (await call("join/finish", {reply: back})).code === 200);
let s = (await call("state")).j;
ok("state: lab-p is a partner, its owner key pinned at the join", s.partners.some((p) => p.name === "lab-p" && p.owner === "Owner P"));

console.log("owner_agent: pinning an owner key from the dashboard");
const pb = JSON.parse(readFileSync(P + "/vllm_proxy_otp/federation/owner/owner.json", "utf8"));
execFileSync("rm", ["-f", T + "/node/vllm_proxy_otp/federation/tls/peers/lab-p.owner.json"]);   // as if joined before owner keys
const pi = (await call("owner/pin-inspect", {name: "lab-p", binding: pb})).j;
ok("pin-inspect: the owner and the fingerprint", pi.owner === "Owner P" && pi.owner_sha256 === pb.owner_sha256);
ok("pin signed by another key: refused",
   (await call("owner/pin", {name: "lab-p", binding: pb, at: pi.at, typed: pb.owner_sha256.slice(0, 20), signature: await OC.sign(otherKey, pi.message)})).code === 422);
ok("pin with the owner's consent",
   (await call("owner/pin", {name: "lab-p", binding: pb, at: pi.at, typed: pb.owner_sha256.slice(0, 20), signature: await OC.sign(sk, pi.message)})).code === 200
   && existsSync(T + "/node/vllm_proxy_otp/federation/tls/peers/lab-p.owner.json"));

console.log(`\nowner_agent (joining, pinning): ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS
rc2=$?

# ── the charter and the node keys through the dashboard ──────────────────────
variant() {   # dir, python edit of c (charter.json) and md (CHARTER.md)
    rm -rf "$1"; cp -r "$REPO/docs/charter" "$1"
    python3 - "$1" "$2" <<'PY'
import json, sys
d, edit = sys.argv[1], sys.argv[2]
c = json.load(open(d + "/charter.json")); md = open(d + "/CHARTER.md").read()
exec(edit)
json.dump(c, open(d + "/charter.json", "w"), indent=2); open(d + "/CHARTER.md", "w").write(md)
PY
}
cp -r "$N/docs/charter" "$T/charter-v1"
variant "$T/charter-v2" "c['previous'] = '$H1'; c['version'] += 1; md += '\n(the next version)\n'; c['absolute_categories'].append('P2.terrorism')"
H2=$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$T/charter-v2'))")
variant "$T/charter-v3" "c['previous'] = '$H2'; c['version'] += 2; md += '\n(the one after)\n'; c['absolute_categories'] = [x for x in c['absolute_categories'] if not x.startswith('P5.')]; [p.update(absolute=False) for p in c['principles'] if p.get('id') == 'P5']"

node --input-type=module - "$REPO" "$PORT" "$(cat "$T/cfg/agent.key")" "$T" "$P" "$H1" "$H2" <<'JS'
import { readFileSync, existsSync, readdirSync } from "node:fs";
import { execFileSync } from "node:child_process";
const [repo, port, key, T, P, H1, H2] = process.argv.slice(2);
eval(readFileSync(repo + "/owner_agent_otp/priv/owner-crypto.js", "utf8"));
const OC = globalThis.FvllmpOwnerCrypto, base = `http://127.0.0.1:${port}/api/`;
let pass = 0, fail = 0;
const ok = (what, c) => { console.log(`  ${c ? "ok  " : "FAIL"} ${what}`); c ? pass++ : fail++; };
const call = async (path, body) => {
  const h = {"x-owner-agent-key": key};
  const opt = body === undefined ? {headers: h} : {method: "POST", headers: {"content-type": "application/json", "x-requested-with": "fvllmp", ...h}, body: JSON.stringify(body)};
  const r = await fetch(base + path, opt); return {code: r.status, j: await r.json().catch(() => ({}))};
};
const useCharter = (v) => sh(`rm -rf '${T}/node/docs/charter' && cp -r '${T}/charter-${v}' '${T}/node/docs/charter'`);
const fp = (crt) => sh(`openssl x509 -in '${crt}' -noout -fingerprint -sha256`).split("=")[1].replace(/:/g, "").trim().toLowerCase();
const sk = await OC.loadKey((await call("owner/key")).j.pem, "a long passphrase 1");
const otherKey = await OC.loadKey((await OC.newKey("some other passphrase")).pem, "some other passphrase");
const TLS = T + "/node/vllm_proxy_otp/federation/tls";

console.log("owner_agent: the charter from the dashboard");
const sh = (cmd) => execFileSync("bash", ["-c", cmd]).toString();
let c = (await call("charter")).j;
const V = c.version;
ok("the current version: accepted (the whole chain), its text and hash", c.accepted === true && c.hash === H1 && V >= 1 && c.latest_version === V && /charter/i.test(c.text));
useCharter("v2");
c = (await call("charter")).j;
ok("a tightened next version: to accept, and it may be", c.hash === H2 && c.version === V + 1 && c.accepted === false && c.acceptable === true);
ok("message: needs the owner's name", (await call("charter/message", {})).code === 400);
let m = (await call("charter/message", {by: "Owner O"})).j;
ok("message: what the owner signs (no certificate: a key change keeps it)", m.message === `fvllmp-charter-owner|${H2}|lab-o|${m.at}|Owner O`);
ok("accept with a wrong hash typed: refused",
   (await call("charter/accept", {by: "Owner O", at: m.at, typed: "00000000", signature: await OC.sign(sk, m.message)})).code === 422);
ok("accept signed by another key: refused",
   (await call("charter/accept", {by: "Owner O", at: m.at, typed: H2.slice(0, 8), signature: await OC.sign(otherKey, m.message)})).code === 422);
ok("  ... and not accepted", !(await call("charter")).j.accepted);
ok("accept with the owner's signature",
   (await call("charter/accept", {by: "Owner O", at: m.at, typed: H2.slice(0, 8), signature: await OC.sign(sk, m.message)})).code === 200);
const rec = JSON.parse(readFileSync(T + `/node/vllm_proxy_otp/federation/charter/accepted/${H2}.json`, "utf8"));
ok("  ... recorded with the owner's signature", (await call("charter")).j.accepted && !!rec.owner_signature && rec.accepted_by === "Owner O");
useCharter("v3");
c = (await call("charter")).j;
ok("the one after, weakening the core: shown as not acceptable", c.acceptable === false && /P5\./.test(c.chain));
m = (await call("charter/message", {by: "Owner O"})).j;
const H3 = c.hash;
ok("  ... and refused even with the owner's signature",
   (await call("charter/accept", {by: "Owner O", at: m.at || "x", typed: H3.slice(0, 8), signature: await OC.sign(sk, m.message || "x")})).code === 422
   && !existsSync(T + `/node/vllm_proxy_otp/federation/charter/accepted/${H3}.json`));
useCharter("v1");

console.log("owner_agent: changing this node's key from the dashboard");
const OLD = fp(TLS + "/node.crt");
const rm = (await call("rotate/message", {})).j;
ok("message: the new key, and what the owner signs", /^[0-9a-f]{64}$/.test(rm.new_cert_sha256) && rm.new_cert_sha256 !== OLD
   && rm.message === `fvllmp-key-rotation|lab-o|${OLD}|${rm.new_cert_sha256}|${rm.at}`);
ok("statement signed by another key: refused", (await call("rotate", {at: rm.at, signature: await OC.sign(otherKey, rm.message)})).code === 422);
const st = await call("rotate", {at: rm.at, signature: await OC.sign(sk, rm.message)});
ok("statement with the owner's signature, for the partners", st.code === 200 && st.j.statement && /rotation\.json$/.test(st.j.file));
ok("state: a key change under way", (await call("state")).j.rotation_pending === true);
// lab-p's owner accepts it on the command line
require_write(T + "/lab-o.rotation.json", st.j.statement);
sh(`cd '${P}' && printf '%s\\npw-p-1\\n' '${rm.new_cert_sha256.slice(0, 20)}' | script -qec "OWNER_KEY=${P}/owner.key maintenance/join.sh rotate-accept ${T}/lab-o.rotation.json" /dev/null >/dev/null 2>&1; true`);
ok("the partner accepted it", existsSync(P + "/vllm_proxy_otp/federation/tls/peers/lab-o.next.crt"));
const fm = (await call("rotate/finish-message", {})).j;
ok("finish: what the owner signs", fm.message === `fvllmp-rotate-finish|lab-o|${rm.new_cert_sha256}|${fm.at}`);
ok("finish signed by another key: refused", (await call("rotate/finish", {at: fm.at, signature: await OC.sign(otherKey, fm.message)})).code === 422);
ok("  ... and the node keeps its key", fp(TLS + "/node.crt") === OLD);
ok("finish with the owner's signature: the new key", (await call("rotate/finish", {at: fm.at, signature: await OC.sign(sk, fm.message)})).code === 200
   && fp(TLS + "/node.crt") === rm.new_cert_sha256 && (await call("state")).j.rotation_pending === false);

console.log("owner_agent: a partner's key change from the dashboard");
sh(`cd '${P}' && printf 'pw-p-1\\n' | script -qec "JOIN_OUT=${P}/out OWNER_KEY=${P}/owner.key maintenance/join.sh rotate" /dev/null >/dev/null 2>&1; true`);
const pst = JSON.parse(readFileSync(P + "/out/" + readdirSync(P + "/out").find((f) => /rotation\.json$/.test(f)), "utf8"));
const PNEW = fp(P + "/vllm_proxy_otp/federation/tls/node.next.crt");
const ri = (await call("rotate/inspect", {statement: pst})).j;
ok("inspect: lab-p, its new fingerprint, signed by its owner too", ri.node === "lab-p" && ri.new_cert_sha256 === PNEW && ri.owner_signed === "yes"
   && ri.message === `fvllmp-rotate-accept|lab-o|lab-p|${PNEW}|${ri.at}`);
ok("accept with a wrong fingerprint typed: refused",
   (await call("rotate/accept", {statement: pst, at: ri.at, typed: "00000000", signature: await OC.sign(sk, ri.message)})).code === 422);
ok("accept signed by another key: refused",
   (await call("rotate/accept", {statement: pst, at: ri.at, typed: PNEW.slice(0, 20), signature: await OC.sign(otherKey, ri.message)})).code === 422);
ok("  ... and nothing changed", !existsSync(TLS + "/peers/lab-p.next.crt"));
ok("accept with the owner's consent", (await call("rotate/accept", {statement: pst, at: ri.at, typed: PNEW.slice(0, 20), signature: await OC.sign(sk, ri.message)})).code === 200
   && existsSync(TLS + "/peers/lab-p.next.crt"));
ok("state: lab-p's key change pending", (await call("state")).j.partners.some((p) => p.name === "lab-p" && p.key_change_pending));
ok("a bad name for done: refused", (await call("rotate/done", {name: "../x"})).code === 400);
ok("done: only lab-p's new key is trusted", (await call("rotate/done", {name: "lab-p"})).code === 200 && fp(TLS + "/peers/lab-p.crt") === PNEW
   && !(await call("state")).j.partners.some((p) => p.key_change_pending));

function require_write(f, j) { execFileSync("tee", [f], {input: JSON.stringify(j), stdio: ["pipe", "ignore", "inherit"]}); }
console.log(`\nowner_agent (charter, node keys): ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS
rc3=$?

# ── relay consent from the dashboard (docs/RELAY-DESIGN.md §9.1) ─────────────
cp "$REPO/maintenance/relay_status.py" "$N/maintenance/"
node --input-type=module - "$REPO" "$PORT" "$(cat "$T/cfg/agent.key")" "$T" <<'JS'
import { readFileSync, existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
const [repo, port, key, T] = process.argv.slice(2);
eval(readFileSync(repo + "/owner_agent_otp/priv/owner-crypto.js", "utf8"));
const OC = globalThis.FvllmpOwnerCrypto, base = `http://127.0.0.1:${port}/api/`;
let pass = 0, fail = 0;
const ok = (what, c) => { console.log(`  ${c ? "ok  " : "FAIL"} ${what}`); c ? pass++ : fail++; };
const call = async (path, body) => {
  const h = {"x-owner-agent-key": key};
  const opt = body === undefined ? {headers: h} : {method: "POST", headers: {"content-type": "application/json", "x-requested-with": "fvllmp", ...h}, body: JSON.stringify(body)};
  const r = await fetch(base + path, opt); return {code: r.status, j: await r.json().catch(() => ({}))};
};
const sk = await OC.loadKey((await call("owner/key")).j.pem, "a long passphrase 1");
const otherKey = await OC.loadKey((await OC.newKey("some other passphrase")).pem, "some other passphrase");
const RD = T + "/node/vllm_proxy_otp/federation/relay";
const cert = execFileSync("openssl", ["x509", "-in", T + "/node/vllm_proxy_otp/federation/tls/node.crt", "-noout", "-fingerprint", "-sha256"])
  .toString().split("=")[1].replace(/:/g, "").trim().toLowerCase();

console.log("owner_agent: relay consent from the dashboard");
let r = (await call("relay")).j;
ok("no consent yet, no proxy here (shown as such)", r.consent === null && r.proxy === null && Array.isArray(r.models));
const choice = {send: ["model-b", "model-a"], relay: true, serve: ["model-a"]};
ok("a bad model name: refused", (await call("relay/message", {...choice, send: ["../x"]})).code === 400);
const m = (await call("relay/message", choice)).j;
ok("message: what the owner signs", m.message === `fvllmp-relay-consent|lab-o|${cert}|model-a,model-b|yes|model-a|${m.at}`);
ok("consent signed by another key: refused", (await call("relay/consent", {...choice, at: m.at, signature: await OC.sign(otherKey, m.message)})).code === 422
   && !existsSync(RD + "/consent.json"));
ok("consent with the owner's signature", (await call("relay/consent", {...choice, at: m.at, signature: await OC.sign(sk, m.message)})).code === 200);
const c = JSON.parse(readFileSync(RD + "/consent.json", "utf8"));
ok("  ... written as the proxy reads it", c.node === "lab-o" && c.cert_sha256 === cert && c.relay === true
   && JSON.stringify(c.send) === '["model-a","model-b"]' && !!c.owner_sig);
r = (await call("relay")).j;
ok("the page shows it, without the signature", r.consent && r.consent.relay === true && !("owner_sig" in r.consent));
ok("slots for relayed work", (await call("relay/share", {model: "model-a", slots: 2})).code === 200 && (await call("relay")).j.shares["model-a"] === 2);
ok("a bad slot count: refused", (await call("relay/share", {model: "model-a", slots: -1})).code === 400);
ok("block a DGX", (await call("relay/block", {node: "dgx-x"})).code === 200 && JSON.stringify((await call("relay")).j.blocked) === '["dgx-x"]');
ok("a bad name: refused", (await call("relay/block", {node: "../x"})).code === 422);
ok("unblock it", (await call("relay/unblock", {node: "dgx-x"})).code === 200 && (await call("relay")).j.blocked.length === 0);
ok("withdraw the consent", (await call("relay/off", {})).code === 200 && !existsSync(RD + "/consent.json"));
console.log("owner_agent: being listed for other owners");
ok("listing: a contact and a region are needed", (await call("relay/list-message", {contact: "", region: "x"})).code === 400);
const lm = (await call("relay/list-message", {contact: "owner-o@lab.example", region: "Sofia"})).j;
ok("listing: what the owner signs", lm.message === `fvllmp-listing|lab-o|${cert}|owner-o@lab.example|Sofia|${lm.at}`);
ok("listing signed by another key: refused", (await call("relay/list", {contact: "owner-o@lab.example", region: "Sofia", at: lm.at,
   signature: await OC.sign(otherKey, lm.message)})).code === 422 && !existsSync(RD + "/listing.json"));
ok("listed, with the owner's signature", (await call("relay/list", {contact: "owner-o@lab.example", region: "Sofia", at: lm.at,
   signature: await OC.sign(sk, lm.message)})).code === 200 && (await call("relay")).j.listing.region === "Sofia");
ok("unlisted", (await call("relay/unlist", {})).code === 200 && !existsSync(RD + "/listing.json"));
console.log("owner_agent: charter refusals and overrides");
ok("refusals: the proxy not answering is said, not hidden", !!(await call("charter/refusals")).j.error);
ok("override: a bad check id refused", (await call("charter/override-message", {id: "xyz"})).code === 400);
const ov = (await call("charter/override-message", {id: "0123456789abcdef"})).j;
ok("override: what the owner signs", ov.message === `fvllmp-charter-override|lab-o|0123456789abcdef|${ov.at}`);
ok("override signed by another key: refused before anything is sent",
   (await call("charter/override", {id: "0123456789abcdef", at: ov.at, signature: await OC.sign(otherKey, ov.message)})).code === 422);
ok("override with the owner's signature, no proxy to take it: not done",
   (await call("charter/override", {id: "0123456789abcdef", at: ov.at, signature: await OC.sign(sk, ov.message)})).code === 422);
console.log(`\nowner_agent (relay, charter overrides): ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS
rc4=$?
exit $(( rc1 || rc2 || rc3 || rc4 ))
