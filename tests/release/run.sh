#!/usr/bin/env bash
# Release endorsements (maintenance/release.sh), on a node in a scratch
# directory and a small release: what an owner may endorse, and what a
# newcomer's verify accepts.
#
#   tests/release/run.sh
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export FVLLMP_NO_RELOAD=1 PAGER=cat
pass=0 fail=0
ok()  { echo "  ok   $*"; pass=$((pass + 1)); }
bad() { echo "  FAIL $*"; fail=$((fail + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
refuses() { local what=$1; shift; if "$@" >/dev/null 2>&1; then bad "$what"; else ok "$what"; fi; }

N=$T/node
mkdir -p "$N/maintenance" "$N/ui_gate/servers" "$N/vllm_proxy_otp/federation" "$N/docs" "$N/tests/l1/results"
cp "$REPO/maintenance/federation.sh" "$REPO/maintenance/charter_chain.py" "$REPO/maintenance/release.sh" "$REPO/maintenance/fetch_release.sh" "$REPO/maintenance/owner.sh" "$N/maintenance/"
export OWNER_KEY=$T/owner/owner.key
cp -r "$REPO/docs/charter" "$N/docs/"
cp "$REPO/ui_gate/servers/federation-tls.conf.off" "$N/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-r\nFVLLMP_HOST=10.60.0.7\n' > "$N/.env"
( cd "$N" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
H1=$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$REPO/docs/charter'))")
"$REPO/tests/charter_accept_chain.sh" "$N" "Owner R"

l1() {   # l1 <failures> <n> <age> [sections]
    python3 -c "
import json,sys
secs = sys.argv[3] if len(sys.argv) > 3 else 'ABCDEFG'
json.dump({'counts': {'PASS': 30, 'FAIL': int(sys.argv[1])}, 'results': [{'section': s, 'status': 'PASS'} for s in secs]}, open(sys.argv[2], 'w'))" \
        "$1" "$N/tests/l1/results/l1-$2.json" ${4:-}
    touch -d "$3" "$N/tests/l1/results/l1-$2.json"
}
release() {   # release <dir> <charter hash>
    mkdir -p "$1"; echo "an image" > "$1/image.tar.zst"; echo "the installer" > "$1/install.sh"
    printf '{"fvllmp_release": 1, "version": "fvllmp-test-1", "commit": "%s", "charter_hash": "%s"}\n' "$(printf a%.0s {1..40})" "$2" > "$1/RELEASE.json"
    ( cd "$1" && sha256sum image.tar.zst install.sh RELEASE.json > SHA256SUMS )
}
endorse() { ( cd "$N" && printf '%s\n' "${2:-endorse}" | script -qec "maintenance/release.sh endorse $1" /dev/null ); }
verify() { bash "$REPO/maintenance/release.sh" verify "$1"; }

echo "release endorsements"
R=$T/rel; release "$R" "$H1"
l1 0 1 "1 hour ago"

refuses "an endorsement outside a terminal" bash -c "cd '$N' && echo endorse | maintenance/release.sh endorse '$R'"
endorse "$R" no >/dev/null 2>&1
check "not endorsed unless the owner types endorse" test ! -e "$R/endorsements/lab-r.json"
endorse "$R" >/dev/null 2>&1
check "the owner endorses a release it checked" test -f "$R/endorsements/lab-r.json"
check "verify: the files and the endorsement check" verify "$R"
check "verify names the node and its fingerprint" bash -c "bash '$REPO/maintenance/release.sh' verify '$R' | grep -q 'endorsed by lab-r'"
refuses "an endorsement holds no private key" grep -q "PRIVATE KEY" "$R/endorsements/lab-r.json"

echo "serve"
mkdir -p "$T/home/fvllmp-releases"; cp -r "$R" "$T/home/fvllmp-releases/fvllmp-test-1"
( cd "$N" && HOME=$T/home FVLLMP_RELEASES_DIR= maintenance/release.sh serve "$T/home/fvllmp-releases/fvllmp-test-1" ) >/dev/null 2>&1
check "serve without FVLLMP_RELEASES_DIR uses ~/fvllmp-releases" test "$(readlink "$T/home/fvllmp-releases/current")" = fvllmp-test-1
check "  ... and writes the index and fetch.sh" test -f "$T/home/fvllmp-releases/fvllmp-test-1/index.json" -a -f "$T/home/fvllmp-releases/fetch.sh"
refuses "serve: a release outside the releases directory" bash -c "cd '$N' && HOME='$T/home' maintenance/release.sh serve '$R'"

echo "endorse: what must be refused"
R2=$T/rel2; release "$R2" "$H1"; echo "changed" >> "$R2/image.tar.zst"
refuses "files that do not match their checksums" endorse "$R2"
check "  ... no endorsement written" test ! -e "$R2/endorsements/lab-r.json"
R3=$T/rel3; release "$R3" "$(printf 'b%.0s' {1..64})"
endorse "$R3" >/dev/null 2>&1
check "a charter version this owner did not accept" test ! -e "$R3/endorsements/lab-r.json"
R4=$T/rel4; release "$R4" "$H1"; l1 1 2 "10 minutes ago"
endorse "$R4" >/dev/null 2>&1
check "the node's latest L1 run has a failure" test ! -e "$R4/endorsements/lab-r.json"
rm -f "$N"/tests/l1/results/*; l1 0 3 "3 days ago"
endorse "$R4" >/dev/null 2>&1
check "the node's latest L1 run is older than 48 hours" test ! -e "$R4/endorsements/lab-r.json"
rm -f "$N"/tests/l1/results/*; l1 0 5 "5 minutes ago" E
endorse "$R4" >/dev/null 2>&1
check "the node's latest L1 run was not whole (--only E)" test ! -e "$R4/endorsements/lab-r.json"

echo "the owner's key"
( cd "$N" && printf 'pw-r-1\npw-r-1\npw-r-1\npw-r-1\n' | script -qec "maintenance/owner.sh init 'Owner R'" /dev/null ) >/dev/null 2>&1
check "owner.sh init: an encrypted owner key and a binding that checks" bash -c "head -1 '$OWNER_KEY' | grep -q ENCRYPTED && cd '$N' && maintenance/owner.sh show | grep -q 'binding: ok'"
l1 0 9 "1 minute ago"
R6=$T/rel6; release "$R6" "$H1"
( cd "$N" && printf 'endorse\nwrong-pass\n' | script -qec "maintenance/release.sh endorse $R6" /dev/null ) >/dev/null 2>&1
check "endorse with a wrong passphrase: no endorsement" test ! -e "$R6/endorsements/lab-r.json"
( cd "$N" && printf 'endorse\npw-r-1\n' | script -qec "maintenance/release.sh endorse $R6" /dev/null ) >/dev/null 2>&1
check "endorse with the owner's passphrase: signed by the owner too" grep -q owner_signature "$R6/endorsements/lab-r.json"
check "verify names the owner" bash -c "bash '$REPO/maintenance/release.sh' verify '$R6' | grep -q 'owner Owner R'"
cp -r "$R6" "$T/badowner"
python3 -c "import json,sys;e=json.load(open(sys.argv[1]));e['owner_signature']=e['owner_signature'][::-1];json.dump(e,open(sys.argv[1],'w'))" "$T/badowner/endorsements/lab-r.json"
refuses "verify: an endorsement with a broken owner signature" verify "$T/badowner"

echo "signing in the owner's browser (the dashboard's path, imitated with openssl)"
N2=$T/node2; mkdir -p "$N2/maintenance" "$N2/ui_gate/servers" "$N2/vllm_proxy_otp/federation" "$N2/docs" "$N2/tests/l1/results"
cp "$N"/maintenance/* "$N2/maintenance/"; cp -r "$REPO/docs/charter" "$N2/docs/"; cp "$REPO/ui_gate/servers/federation-tls.conf.off" "$N2/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-w\nFVLLMP_HOST=10.60.0.8\n' > "$N2/.env"
( cd "$N2" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
"$REPO/tests/charter_accept_chain.sh" "$N2" "Owner W"
# "The browser": a key encrypted with the passphrase, its public half, and the binding signed.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -aes-256-cbc -pass pass:pw-w -out "$T/w.pem" 2>/dev/null
openssl pkey -in "$T/w.pem" -passin pass:pw-w -pubout -out "$T/w.pub.pem" 2>/dev/null
WFP=$(openssl pkey -pubin -in "$T/w.pub.pem" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
bsig=$(printf 'fvllmp-owner|lab-w|Owner W|%s' "$WFP" | openssl dgst -sha256 -sign "$T/w.pem" -passin pass:pw-w | base64 -w0)
refuses "adopt: a binding signature that does not check" bash -c "cd '$N2' && OWNER_KEY='$T/w-owner.key' maintenance/owner.sh adopt 'Owner W' '$T/w.pem' '${bsig::-8}AAAAAAA='"
( cd "$N2" && OWNER_KEY=$T/w-owner.key maintenance/owner.sh adopt "Owner W" "$T/w.pem" "$bsig" ) >/dev/null 2>&1
check "adopt: the browser's key kept, encrypted; the binding checks" bash -c "head -1 '$T/w-owner.key' | grep -q ENCRYPTED && cd '$N2' && maintenance/owner.sh show | grep -q 'binding: ok'"
printf '{"counts": {"PASS": 30, "FAIL": 0}, "results": [%s]}\n' "$(printf '{"section": "%s"},' A B C D E F | sed 's/,$//'),{\"section\": \"G\"}" > "$N2/tests/l1/results/l1-1.json"
R7=$T/rel7; release "$R7" "$H1"
AT=2026-11-21T10:00:00Z
msg=$( cd "$N2" && FVLLMP_AT=$AT maintenance/release.sh message "$R7" )
wsig=$(printf '%s' "$msg" | openssl dgst -sha256 -sign "$T/w.pem" -passin pass:pw-w | base64 -w0)
refuses "endorse: a signature for another time (another message)" bash -c "cd '$N2' && FVLLMP_AT=2026-11-21T10:00:01Z FVLLMP_OWNER_SIGNATURE='$wsig' maintenance/release.sh endorse '$R7' </dev/null"
check "  ... no endorsement written" test ! -e "$R7/endorsements/lab-w.json"
( cd "$N2" && FVLLMP_AT=$AT FVLLMP_OWNER_SIGNATURE=$wsig maintenance/release.sh endorse "$R7" </dev/null ) >/dev/null 2>&1
check "endorse with the browser's signature, no terminal" grep -q owner_signature "$R7/endorsements/lab-w.json"
check "  ... and it verifies, naming the owner" bash -c "bash '$REPO/maintenance/release.sh' verify '$R7' | grep -q 'owner Owner W'"

echo "verify: what must be refused"
cp -r "$R" "$T/tampered"; echo "a backdoor" >> "$T/tampered/install.sh"
refuses "a release changed after it was endorsed" verify "$T/tampered"
cp -r "$R" "$T/forged"
python3 -c "import json,sys;e=json.load(open(sys.argv[1]));e['signature']=e['signature'][::-1];json.dump(e,open(sys.argv[1],'w'))" "$T/forged/endorsements/lab-r.json"
refuses "an endorsement with a broken signature" verify "$T/forged"
cp -r "$R" "$T/swapped"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=lab-r \
    -keyout "$T/evil.key" -out "$T/evil.crt" 2>/dev/null
python3 -c "
import json,sys,subprocess
e=json.load(open(sys.argv[1])); c=open(sys.argv[2]).read()
e['cert']=c
e['cert_sha256']=subprocess.run(['openssl','x509','-in',sys.argv[2],'-noout','-fingerprint','-sha256'],capture_output=True,text=True).stdout.split('=')[1].strip().replace(':','').lower()
json.dump(e,open(sys.argv[1],'w'))" "$T/swapped/endorsements/lab-r.json" "$T/evil.crt"
refuses "an endorsement whose certificate was swapped (same name)" verify "$T/swapped"

echo "a release whose charter is a draft (2026-11-21: version 2, accepted by nobody yet)"
# This owner has accepted version 1 only: version 2 is retired here.
V1=$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$REPO/docs/charter/versions/1'))")
( cd "$N" && FVLLMP_NO_RELOAD=1 maintenance/federation.sh charter retire "$H1" ) >/dev/null 2>&1
check "  (setup: version 1 accepted, the head not)" bash -c "test -f '$N/vllm_proxy_otp/federation/charter/accepted/$V1.json' -a ! -f '$N/vllm_proxy_otp/federation/charter/accepted/$H1.json'"
rm -f "$N"/tests/l1/results/*; l1 0 5 "1 hour ago"
endorse_pw() { ( cd "$N" && printf 'endorse\npw-r-1\n' | script -qec "maintenance/release.sh endorse $1" /dev/null ); }
release_src() {   # release_src <dir> <charter dir for the source> <charter hash named>
    release "$1" "$3"
    mkdir -p "$1.src/fvllmp/docs"; cp -r "$2" "$1.src/fvllmp/docs/charter"
    tar -czf "$1/source.tar.gz" -C "$1.src" fvllmp
    ( cd "$1" && sha256sum image.tar.zst install.sh RELEASE.json source.tar.gz > SHA256SUMS )
}
R10=$T/rel10; release_src "$R10" "$REPO/docs/charter" "$H1"
endorse_pw "$R10" >/dev/null 2>&1
check "a draft that follows a version accepted here, the core kept: endorsed" test -f "$R10/endorsements/lab-r.json"
W=$T/weak; cp -r "$REPO/docs/charter" "$W"
python3 - "$W/charter.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["absolute_categories"] = [a for a in c["absolute_categories"] if not a.startswith("P3")]
for p in c["principles"]:
    if p["id"] == "P3": p["absolute"] = False
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY
HW=$(python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash('$W'))")
R11=$T/rel11; release_src "$R11" "$W" "$HW"
endorse_pw "$R11" >/dev/null 2>&1
check "a draft that weakens the core (P3 no longer absolute): not endorsed" test ! -e "$R11/endorsements/lab-r.json"
R12=$T/rel12; release_src "$R12" "$W" "$H1"
endorse_pw "$R12" >/dev/null 2>&1
check "RELEASE.json names the good draft, its source holds a weakened one: not endorsed" test ! -e "$R12/endorsements/lab-r.json"
R13=$T/rel13; release "$R13" "$(printf 'c%.0s' {1..64})"
endorse_pw "$R13" >/dev/null 2>&1
check "a charter not accepted here and no source to check it: not endorsed" test ! -e "$R13/endorsements/lab-r.json"

echo
echo "release: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
