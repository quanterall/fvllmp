#!/usr/bin/env bash
# Joining two FVLLMP nodes: both owners, three steps each (docs/LAB-NODE.md,
# "Joining"). Nothing central: the two owners exchange files over any channel
# they like (mail, a USB stick) and confirm each other's certificate by voice.
#
#   maintenance/join.sh card
#       this node's join card: its name, its gate address, its certificate and
#       its owner's signed acceptance of the charter. No secrets. Prints the
#       certificate's fingerprint: read it out to the other owner by phone or
#       in person.
#   maintenance/join.sh accept <their card>
#       checks the other node's card (its certificate, and that its owner
#       accepted the same charter, signed with that certificate), then asks
#       for the fingerprint its owner read out. Only then: trusts the
#       certificate, makes a member token for that node, and writes a reply
#       with the token encrypted to that node's certificate. Send them the
#       reply over any channel: only their node can open it.
#   maintenance/join.sh finish <their reply>
#       opens the token with this node's key, sets the other node as a peer,
#       switches the federation on and restarts vllm-proxy (a few seconds).
#   maintenance/join.sh status
#       each node joined here: card accepted, trusted, member, peer, link
#   maintenance/join.sh leave <name>
#       ends the link with <name> on this side: its token, its certificate
#       and the peer entry go; restarts vllm-proxy.
#
# A node's key changes (docs/LAB-NODE.md, "Changing a node's key"): only its
# owner can do it, and every partner confirms it by voice, as when joining.
#
#   maintenance/join.sh rotate                 (on the node whose key changes)
#       a new key, and a statement of the change signed with the OLD key; send
#       it to every partner and read them the new fingerprint by phone
#   maintenance/join.sh rotate-accept <statement>   (on each partner)
#       checks it is signed by the certificate pinned here for that node, and
#       the fingerprint read out; then trusts the new certificate beside the
#       old one, so nothing drops while the node switches
#   maintenance/join.sh rotate-finish          (on the node, once its partners accepted)
#       switches to the new key; re-signs this owner's charter acceptances
#       with it (they are bound to the key); restarts vllm-proxy
#   maintenance/join.sh rotate-done <name>     (on each partner, after that)
#       the new certificate becomes the only one for <name>
#
# Joining lends nothing. Each owner then decides on the owner's page what the
# other node may do (tasks: accept, images, limits), and with
# `federation.sh lend` which model slots it may use.
#
# Order: both run `card` and exchange the cards; both run `accept` on the
# other's card and exchange the replies; both run `finish` on the reply.
set -euo pipefail
cd "$(dirname "$0")/.."

FED=maintenance/federation.sh
FEDDIR=vllm_proxy_otp/federation
TLS=$FEDDIR/tls
CHDIR=$FEDDIR/charter
J=$FEDDIR/join            # the cards accepted here (public)
OUT=${JOIN_OUT:-$HOME/fvllmp-join}   # where card and reply files are written

die() { echo "join: $*" >&2; exit 1; }
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
name_ok() { [[ $1 =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || die "node name: 2-31 lowercase letters, digits, '-' ($1)"; }
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f'; }
spaced() { sed 's/.\{4\}/& /g; s/ $//' <<<"$1"; }
# How much of a fingerprint the owner types back: 20 hex characters (80 bits),
# five groups of four. 8 (32 bits) let someone who controls the channel a card
# travels on make a certificate with the same first 8 in about 2^32 tries.
FP_TYPED=20
tty_needed() { [[ -t 0 ]] || die "$1 is the owner's own decision: run it in a terminal"; }

# The charter's identity, as federation.sh computes it.
charter_hash() {
    python3 - "$1" <<'PY'
import hashlib, json, sys
d = sys.argv[1]
md = open(d + "/CHARTER.md", "rb").read()
js = json.dumps(json.load(open(d + "/charter.json", encoding="utf-8")),
                sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
print(hashlib.sha256(b"dgx-federation-charter\n" + hashlib.sha256(md).digest()
                     + hashlib.sha256(js).digest()).hexdigest())
PY
}

# jget <file> <key>: a top-level string, or "charter.<key>" from the card's record.
jget() {
    python3 - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    d = d.get(k, "") if isinstance(d, dict) else ""
# Exactly as stored, no newline added: the reply's signature covers the
# token's bytes (and $(...) drops a trailing newline anyway).
sys.stdout.write(d if isinstance(d, str) else json.dumps(d))
PY
}

# verify_acceptance <cert> <hash> <node> <at> <cert_sha256> <by> <signature b64>
verify_acceptance() {
    printf 'fvllmp-charter-accept|%s|%s|%s|%s|%s' "$2" "$3" "$4" "$5" "$6" \
        | openssl dgst -sha256 -verify <(openssl x509 -in "$1" -pubkey -noout) \
                  -signature <(printf '%s' "$7" | base64 -d) >/dev/null 2>&1
}

me=$(get_env FEDERATION_NAME || true)
[[ -n $me ]] || die "no FEDERATION_NAME in .env"
own_ready() {
    [[ -f $TLS/node.crt && -f $TLS/node.key ]] || die "this node has no certificate yet: $FED tls init"
    H=$(charter_hash docs/charter)
    [[ -f $CHDIR/accepted/$H.json ]] \
        || die "this node's owner has not accepted the charter (version $H): $FED charter accept"
    # No owner takes part without signing it with their owner key (2026-11-21).
    [[ -f $FEDDIR/owner/owner.json ]] \
        || die "this node has no owner key yet: the Owner page, Step 1 (or maintenance/owner.sh)"
    grep -q '"owner_signature"' "$CHDIR/accepted/$H.json" \
        || die "this node's owner has not signed the charter with their owner key: the Owner page, Step 4"
}

restart_proxy() {
    [[ ${FVLLMP_NO_RELOAD:-0} == 1 ]] && { echo "join: (no restart: FVLLMP_NO_RELOAD)" >&2; return 0; }
    docker compose up -d --no-deps --force-recreate vllm-proxy >/dev/null 2>&1 || die "vllm-proxy did not restart"
    local i
    for i in $(seq 1 30); do
        [[ $(docker inspect -f '{{.State.Health.Status}}' vllm-proxy 2>/dev/null) == healthy ]] && return 0
        sleep 2
    done
    die "vllm-proxy is not healthy after the restart: docker logs --tail 40 vllm-proxy"
}

mkdir -p "$OUT"
case "${1:-}" in
card)
    own_ready
    host=$(get_env FVLLMP_HOST || true)
    [[ -n $host ]] || die "no FVLLMP_HOST in .env (the address other nodes reach this node at)"
    out="$OUT/$me.card.json"
    rurl=$(get_env FVLLMP_RELEASE_URL || true); rurl=${rurl:-https://$host:8403/release/current}
    python3 - "$out" "$me" "https://$host:8402" "$TLS/node.crt" "$(fp "$TLS/node.crt")" "$CHDIR/accepted/$H.json" "$rurl" "$FEDDIR/owner/owner.json" <<'PY'
import json, os, sys
out, node, url, crt, fp, acc, rurl, binding = sys.argv[1:]
card = {"fvllmp_join_card": 1, "node": node, "url": url,
        "cert": open(crt).read(), "cert_sha256": fp,
        "charter": json.load(open(acc)), "release_url": rurl}
if os.path.exists(binding):
    card["owner"] = json.load(open(binding))
open(out, "w").write(json.dumps(card, indent=2, ensure_ascii=False) + "\n")
PY
    chmod 644 "$out"
    echo "join: this node's card: $out (no secrets; send it to the other owner)" >&2
    echo "join: read this fingerprint out to the other owner, by phone or in person:" >&2
    spaced "$(fp "$TLS/node.crt")"
    ;;

accept|inspect)
    # inspect: the same checks as accept, nothing changed; prints what the
    # owner needs to decide (JSON), and the message the owner's consent signs
    # (FVLLMP_AT fixes its time). For the owner's dashboard.
    mode=$1
    [[ $# -eq 2 && -f $2 ]] || die "usage: $mode <their card file>"
    own_ready
    card=$2
    [[ $(jget "$card" fvllmp_join_card) == 1 ]] || die "$card is not a join card"
    them=$(jget "$card" node); name_ok "$them"
    [[ $them != "$me" ]] || die "that is this node's own card"
    url=$(jget "$card" url)
    [[ $url =~ ^https://[A-Za-z0-9.-]+:8402$ ]] || die "the card's address is not https://<host>:8402: $url"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    jget "$card" cert > "$tmp/their.crt"
    [[ $(grep -c 'BEGIN CERTIFICATE' "$tmp/their.crt") -eq 1 ]] || die "the card holds no single certificate"
    openssl x509 -in "$tmp/their.crt" -noout -checkend 0 >/dev/null 2>&1 || die "their certificate is expired or unreadable"
    cfp=$(fp "$tmp/their.crt")
    [[ $cfp == "$(jget "$card" cert_sha256)" ]] || die "the card's fingerprint does not match its certificate"
    cn=$(openssl x509 -in "$tmp/their.crt" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p')
    [[ $cn == "$them" ]] || die "the certificate is for '$cn', the card says '$them'"

    # Their owner's acceptance of the charter, signed with that certificate,
    # for the version this node's owner accepted.
    ch=$(jget "$card" charter.charter_hash)
    [[ $ch == "$H" ]] \
        || die "they accepted charter ${ch:0:12}…, this node ${H:0:12}…: both owners must accept the same version"
    [[ $(jget "$card" charter.node) == "$them" && $(jget "$card" charter.cert_sha256) == "$cfp" ]] \
        || die "the charter acceptance in the card is not this node's"
    verify_acceptance "$tmp/their.crt" "$ch" "$them" "$(jget "$card" charter.accepted_at)" "$cfp" \
        "$(jget "$card" charter.accepted_by)" "$(jget "$card" charter.signature)" \
        || die "the charter acceptance in the card is not signed by its certificate"

    # MANIFEST.md principle 8: it passes the federation on. Its current
    # release must carry its own endorsement, signed with this certificate,
    # and a charter version this node's owner accepted too.
    rurl=$(jget "$card" release_url)
    [[ $rurl =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/-]*$ ]] || die "the card names no release address: $them does not pass the federation on"
    for f in RELEASE.json SHA256SUMS "endorsements/$them.json"; do
        curl -fsSk --max-time 30 -o "$tmp/$(basename "$f")" "$rurl/$f" \
            || die "$them serves no endorsed release at $rurl ($f): it does not pass the federation on (MANIFEST.md, principle 8)"
    done
    rch=$(jget "$tmp/RELEASE.json" charter_hash)
    # Its charter, or an earlier version in its chain (a release may carry a
    # draft not accepted yet: its partners' endorsements checked that it
    # follows without weakening the core, release.sh endorse).
    rok=0
    [[ -f $CHDIR/accepted/$rch.json ]] && rok=1
    for h in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("charter_chain", [])))' "$tmp/RELEASE.json" 2>/dev/null); do
        [[ $h =~ ^[0-9a-f]{64}$ && -f $CHDIR/accepted/$h.json ]] && rok=1
    done
    [[ $rok == 1 ]] || die "$them's release carries charter ${rch:0:12}… and no version in its chain that this node's owner accepted"
    printf 'fvllmp-release|%s|%s|%s|%s|%s|%s' "$(jget "$tmp/RELEASE.json" version)" "$(jget "$tmp/RELEASE.json" commit)" \
           "$(sha256sum < "$tmp/SHA256SUMS" | cut -d' ' -f1)" "$rch" "$them" "$(jget "$tmp/$them.json" at)" \
        | openssl dgst -sha256 -verify <(openssl x509 -in "$tmp/their.crt" -pubkey -noout) \
                  -signature <(jget "$tmp/$them.json" signature | base64 -d) >/dev/null 2>&1 \
        || die "the release $them serves is not endorsed with $them's certificate"

    # The owner's key (maintenance/owner.sh): its binding must check (both the
    # card's node certificate and the owner key signed it); it is pinned here,
    # and a key change of that node will need it. Required, with the owner's
    # signature on the charter (2026-11-21): no owner joins without signing.
    owner_name=""
    [[ -n $(jget "$card" owner) ]] || die "the card has no owner key: its owner must make one and sign the charter first"
    [[ -n $(jget "$card" charter.owner_signature) ]] || die "the card's charter acceptance is not signed by its owner"
    if [[ -n $(jget "$card" owner) ]]; then
        python3 -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["owner"], open(sys.argv[2], "w"))' "$card" "$tmp/owner.json"
        [[ $(jget "$tmp/owner.json" node) == "$them" ]] || die "the card's owner binding is for another node"
        bash maintenance/owner.sh verify "$tmp/owner.json" "$tmp/their.crt" >/dev/null 2>&1 \
            || die "the card's owner binding does not check: not signed by both the node and its owner key"
        owner_name=$(jget "$tmp/owner.json" owner)
        if [[ -n $(jget "$card" charter.owner_signature) ]]; then
            jget "$tmp/owner.json" owner_pub > "$tmp/owner.pub"
            printf 'fvllmp-charter-owner|%s|%s|%s|%s' "$ch" "$them" "$(jget "$card" charter.accepted_at)" "$(jget "$card" charter.accepted_by)" \
                | openssl dgst -sha256 -verify "$tmp/owner.pub" -signature <(jget "$card" charter.owner_signature | base64 -d) >/dev/null 2>&1 \
                || die "the charter acceptance's owner signature does not check"
        fi
    fi

    # The owner's consent: with an owner key, accepting a node is signed by
    # it (the passphrase; or a signature from the owner's dashboard).
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    consent="fvllmp-join-accept|$me|$them|$cfp|$at"
    if [[ $mode == inspect ]]; then
        python3 - "$them" "$url" "$cfp" "$owner_name" "$(jget "$card" charter.accepted_by)" "$(jget "$tmp/RELEASE.json" version)" "$rurl" "$at" "$consent" <<'PY'
import json, sys
k = ["node", "address", "cert_sha256", "owner", "charter_accepted_by", "release", "release_url", "at", "message"]
print(json.dumps(dict(zip(k, sys.argv[1:]))))
PY
        exit 0
    fi
    if [[ -f $FEDDIR/owner/owner.json ]]; then
        source maintenance/owner.sh
        owner_signed || tty_needed "accept"
    else
        tty_needed "accept"
    fi
    echo
    echo "  node:     $them${owner_name:+, owner $owner_name (owner key pinned at this join)}"
    echo "  release:  $(jget "$tmp/RELEASE.json" version), endorsed by $them, served at $rurl"
    echo "  address:  $url"
    echo "  charter:  accepted by $(jget "$card" charter.accepted_by) on $(jget "$card" charter.accepted_at), signed by this certificate"
    echo "  certificate fingerprint (SHA-256):"
    echo "            $(spaced "$cfp")"
    echo
    echo "Compare it with the fingerprint $them's owner read out to you, by phone or in person."
    if [[ -n ${FVLLMP_TYPED:-} ]]; then typed=$FVLLMP_TYPED
    else read -r -p "Type the first 20 characters (five groups of four) they read out (or anything else to stop): " typed; fi
    typed=$(tr -d ' ' <<<"$typed" | tr 'A-F' 'a-f')
    [[ $typed == "${cfp:0:$FP_TYPED}" ]] || die "not the same: nothing changed. Do not join until the fingerprints match."
    if [[ -f $FEDDIR/owner/owner.json ]]; then
        owner_sign "$consent" >/dev/null || die "the owner's consent is not signed: nothing changed"
    fi

    "$FED" tls trust "$them" "$tmp/their.crt" >/dev/null 2>&1 || die "tls trust $them failed"
    if [[ -f $tmp/owner.json ]]; then cp "$tmp/owner.json" "$TLS/peers/$them.owner.json"; chmod 644 "$TLS/peers/$them.owner.json"; fi
    token=$("$FED" member add "$them" 2>/dev/null) || die "member add $them failed"
    [[ $token =~ ^[0-9a-f]{64}$ ]] || die "member add gave no token"
    mkdir -p "$J"; chmod 755 "$J"
    cp "$card" "$J/$them.card.json"; chmod 644 "$J/$them.card.json"

    # The token, encrypted to their certificate (CMS, ECDH + AES-256): only
    # their node's key opens it. The reply is signed with this node's key.
    printf '%s' "$token" | openssl cms -encrypt -recip "$tmp/their.crt" -aes256 -outform PEM > "$tmp/token.pem" \
        || die "could not encrypt the token to their certificate"
    unset token
    sig=$(printf 'fvllmp-join-reply|%s|%s|%s' "$me" "$them" "$(sha256sum < "$tmp/token.pem" | cut -d' ' -f1)" \
          | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
    out="$OUT/$me-to-$them.reply.json"
    python3 - "$out" "$me" "$them" "$tmp/token.pem" "$sig" <<'PY'
import json, sys
out, frm, to, tok, sig = sys.argv[1:]
open(out, "w").write(json.dumps({"fvllmp_join_reply": 1, "from": frm, "to": to,
                                 "token_cms": open(tok).read(), "signature": sig}, indent=2) + "\n")
PY
    chmod 600 "$out"
    echo "join: $them is trusted here and has a member token." >&2
    echo "join: send $out to $them's owner (encrypted: only $them's node can open it)." >&2
    echo "$out"
    ;;

finish)
    [[ $# -eq 2 && -f $2 ]] || die "usage: finish <their reply file>"
    own_ready
    reply=$2
    [[ $(jget "$reply" fvllmp_join_reply) == 1 ]] || die "$reply is not a join reply"
    them=$(jget "$reply" from); name_ok "$them"
    [[ $(jget "$reply" to) == "$me" ]] || die "this reply is for '$(jget "$reply" to)', not for $me"
    [[ -f $J/$them.card.json && -f $TLS/peers/$them.crt ]] \
        || die "accept $them's card first (join.sh accept <their card>)"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    jget "$reply" token_cms > "$tmp/token.pem"
    printf 'fvllmp-join-reply|%s|%s|%s' "$them" "$me" "$(sha256sum < "$tmp/token.pem" | cut -d' ' -f1)" \
        | openssl dgst -sha256 -verify <(openssl x509 -in "$TLS/peers/$them.crt" -pubkey -noout) \
                  -signature <(jget "$reply" signature | base64 -d) >/dev/null 2>&1 \
        || die "the reply is not signed by $them's certificate (the one accepted here)"
    token=$(openssl cms -decrypt -inform PEM -in "$tmp/token.pem" -inkey "$TLS/node.key" -recip "$TLS/node.crt" 2>/dev/null) \
        || die "the reply could not be opened with this node's key"
    [[ $token =~ ^[0-9a-f]{64}$ ]] || die "the reply holds no token"
    url=$(jget "$J/$them.card.json" url)    # from the card accepted here, not from the reply
    "$FED" peer "$them" "$url" "$token" >/dev/null 2>&1 || die "peer $them failed"
    unset token
    "$FED" enable >/dev/null 2>&1 || die "federation enable failed"
    echo "join: $them is a peer ($url); restarting vllm-proxy to load it" >&2
    restart_proxy
    if [[ ${FVLLMP_NO_RELOAD:-0} != 1 ]]; then
        st=$(curl -sf -m 10 http://127.0.0.1:18002/federation | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(next((p.get('status', '?') for p in d.get('peers', []) if p.get('name') == sys.argv[1]), 'missing'))" "$them" || echo "no answer")
        echo "join: $them: $st (it is 'available' once $them has run finish too)" >&2
    fi
    echo "join: done on this side. Nothing is lent yet: on the owner's page, decide what $them may run here." >&2
    ;;

rotate|rotate-message)
    # rotate-message: makes the new key (if not yet), prints the statement's
    # message for FVLLMP_AT and the new fingerprint (JSON): the owner's
    # dashboard signs it in the browser.
    mode=$1
    own_ready
    [[ $mode == rotate-message ]] || { [[ -f $FEDDIR/owner/owner.json && -n ${FVLLMP_OWNER_SIGNATURE:-} ]] || tty_needed "a key change"; }
    if [[ ! -f $TLS/node.next.key ]]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 -subj "/CN=$me" \
            -keyout "$TLS/node.next.key" -out "$TLS/node.next.crt" 2>/dev/null || die "could not make a new key"
        chmod 644 "$TLS/node.next.crt" "$TLS/node.next.key"
    fi
    old=$(fp "$TLS/node.crt"); new=$(fp "$TLS/node.next.crt")
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    rmsg=$(printf 'fvllmp-key-rotation|%s|%s|%s|%s' "$me" "$old" "$new" "$at")
    if [[ $mode == rotate-message ]]; then
        python3 -c 'import json,sys; print(json.dumps(dict(zip(["node","new_cert_sha256","at","message"], sys.argv[1:]))))' "$me" "$new" "$at" "$rmsg"
        exit 0
    fi
    sig=$(printf '%s' "$rmsg" | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
    osig=""
    if [[ -f $FEDDIR/owner/owner.json ]]; then
        # The owner signs the change too: a stolen node key alone cannot.
        source maintenance/owner.sh
        osig=$(owner_sign "$rmsg") || die "the owner key did not sign (passphrase?)"
    fi
    out="$OUT/$me.rotation.json"
    python3 - "$out" "$me" "$old" "$new" "$at" "$sig" "$TLS/node.next.crt" "$osig" <<'PY'
import json, sys
out, node, old, new, at, sig, crt, osig = sys.argv[1:]
st = {"fvllmp_key_rotation": 1, "node": node, "old_cert_sha256": old,
      "new_cert_sha256": new, "new_cert": open(crt).read(), "at": at, "signature": sig}
if osig:
    st["owner_signature"] = osig
open(out, "w").write(json.dumps(st, indent=2) + "\n")
PY
    chmod 644 "$out"
    echo "join: the key change, signed with this node's current key: $out" >&2
    echo "join: send it to every partner, and read them the NEW fingerprint by phone or in person:" >&2
    spaced "$new"
    echo "join: when they have all accepted it: maintenance/join.sh rotate-finish" >&2
    echo "$out"
    ;;

rotate-accept|rotate-inspect)
    mode=$1
    [[ $# -eq 2 && -f $2 ]] || die "usage: $mode <their key change statement>"
    st=$2
    [[ $(jget "$st" fvllmp_key_rotation) == 1 ]] || die "$st is not a key change statement"
    them=$(jget "$st" node); name_ok "$them"
    [[ -f $TLS/peers/$them.crt ]] || die "$them is not a node trusted here"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    jget "$st" new_cert > "$tmp/new.crt"
    old=$(fp "$TLS/peers/$them.crt")
    [[ $(jget "$st" old_cert_sha256) == "$old" ]] || die "the statement is about another certificate than the one pinned here for $them"
    openssl x509 -in "$tmp/new.crt" -noout -checkend 0 >/dev/null 2>&1 || die "the new certificate is expired or unreadable"
    new=$(fp "$tmp/new.crt")
    [[ $new == "$(jget "$st" new_cert_sha256)" && $new != "$old" ]] || die "the new certificate does not match its fingerprint"
    cn=$(openssl x509 -in "$tmp/new.crt" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p')
    [[ $cn == "$them" ]] || die "the new certificate is for '$cn', not $them"
    printf 'fvllmp-key-rotation|%s|%s|%s|%s' "$them" "$old" "$new" "$(jget "$st" at)" \
        | openssl dgst -sha256 -verify <(openssl x509 -in "$TLS/peers/$them.crt" -pubkey -noout) \
                  -signature <(jget "$st" signature | base64 -d) >/dev/null 2>&1 \
        || die "the statement is not signed by the key pinned here for $them: not their owner's"
    # The owner key pinned at join (if any) must have signed it too.
    if [[ -f $TLS/peers/$them.owner.json ]]; then
        jget "$TLS/peers/$them.owner.json" owner_pub > "$tmp/owner.pub"
        printf 'fvllmp-key-rotation|%s|%s|%s|%s' "$them" "$old" "$new" "$(jget "$st" at)" \
            | openssl dgst -sha256 -verify "$tmp/owner.pub" -signature <(jget "$st" owner_signature | base64 -d) >/dev/null 2>&1 \
            || die "the statement is not signed by $them's owner key (pinned here): the node key alone cannot change it"
    fi
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    consent="fvllmp-rotate-accept|$me|$them|$new|$at"
    if [[ $mode == rotate-inspect ]]; then
        python3 -c 'import json,sys; print(json.dumps(dict(zip(["node","new_cert_sha256","owner_signed","at","message"], sys.argv[1:]))))' \
            "$them" "$new" "$([[ -f $TLS/peers/$them.owner.json ]] && echo yes || echo no)" "$at" "$consent"
        exit 0
    fi
    if [[ -f $FEDDIR/owner/owner.json ]]; then source maintenance/owner.sh; owner_signed || tty_needed "rotate-accept"
    else tty_needed "rotate-accept"; fi
    echo
    echo "  $them changes its key (signed with the key pinned here)."
    echo "  new certificate fingerprint (SHA-256):"
    echo "            $(spaced "$new")"
    echo
    if [[ -n ${FVLLMP_TYPED:-} ]]; then typed=$FVLLMP_TYPED
    else read -r -p "Type the first 20 characters (five groups of four) $them's owner read out to you (or anything else to stop): " typed; fi
    typed=$(tr -d ' ' <<<"$typed" | tr 'A-F' 'a-f')
    [[ $typed == "${new:0:$FP_TYPED}" ]] || die "not the same: nothing changed."
    if [[ -f $FEDDIR/owner/owner.json ]]; then
        owner_sign "$consent" >/dev/null || die "the owner's consent is not signed: nothing changed"
    fi
    cp "$tmp/new.crt" "$TLS/peers/$them.next.crt"; chmod 644 "$TLS/peers/$them.next.crt"
    "$FED" tls rebuild >/dev/null 2>&1 || die "tls rebuild failed"
    restart_proxy
    echo "join: $them's new certificate is trusted beside the old one. When $them has switched: maintenance/join.sh rotate-done $them" >&2
    ;;

rotate-finish)
    own_ready
    [[ -f $TLS/node.next.key && -f $TLS/node.next.crt ]] || die "no key change under way (maintenance/join.sh rotate)"
    newfp=$(fp "$TLS/node.next.crt")
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    consent="fvllmp-rotate-finish|$me|$newfp|$at"
    [[ ${2:-} == --message ]] && { python3 -c 'import json,sys; print(json.dumps(dict(zip(["new_cert_sha256","at","message"], sys.argv[1:]))))' "$newfp" "$at" "$consent"; exit 0; }
    if [[ -f $FEDDIR/owner/owner.json && -n ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
        source maintenance/owner.sh
        owner_sign "$consent" >/dev/null || die "the owner's consent is not signed: nothing changed"
    else
        tty_needed "rotate-finish"
        read -r -p "Have all your partners accepted the key change (rotate-accept)? Type yes: " typed
        [[ $typed == yes ]] || die "not confirmed: nothing changed"
        if [[ -f $FEDDIR/owner/owner.json ]]; then
            source maintenance/owner.sh
            owner_sign "$consent" >/dev/null || die "the owner's consent is not signed: nothing changed"
        fi
    fi
    # The owner's charter acceptances are signed with the node's key: re-signed
    # with the new one (same version, same owner, same time accepted).
    for f in "$CHDIR"/accepted/*.json; do
        [[ -f $f ]] || continue
        h=$(jget "$f" charter_hash); n=$(jget "$f" node); at=$(jget "$f" accepted_at); by=$(jget "$f" accepted_by)
        sig=$(printf 'fvllmp-charter-accept|%s|%s|%s|%s|%s' "$h" "$n" "$at" "$newfp" "$by" \
              | openssl dgst -sha256 -sign "$TLS/node.next.key" | base64 -w0)
        python3 - "$f" "$newfp" "$sig" <<'PY'
import json, sys
f, fp, sig = sys.argv[1:]
r = json.load(open(f)); r["cert_sha256"] = fp; r["signature"] = sig
open(f + ".new", "w").write(json.dumps(r, indent=2, ensure_ascii=False) + "\n")
PY
        chmod 644 "$f.new"; mv "$f.new" "$f"
    done
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    cp -p "$TLS/node.key" "$TLS/node.key.retired-$stamp"; cp -p "$TLS/node.crt" "$TLS/node.crt.retired-$stamp"
    chmod 600 "$TLS/node.key.retired-$stamp"
    mv "$TLS/node.next.key" "$TLS/node.key"; mv "$TLS/node.next.crt" "$TLS/node.crt"
    if [[ -f $FEDDIR/owner/owner.json ]]; then   # the binding, signed again by the new node key
        b=$FEDDIR/owner/owner.json
        nsig=$(printf 'fvllmp-owner|%s|%s|%s' "$(jget "$b" node)" "$(jget "$b" owner)" "$(jget "$b" owner_sha256)" \
               | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
        python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); b["node_signature"]=sys.argv[2]; open(sys.argv[1],"w").write(json.dumps(b, indent=2)+"\n")' "$b" "$nsig"
    fi
    "$FED" tls rebuild >/dev/null 2>&1 || die "tls rebuild failed"
    restart_proxy
    echo "join: this node now uses its new key ($(spaced "$newfp" | cut -c1-19)…); the old one is kept as node.key.retired-$stamp." >&2
    echo "join: tell your partners to run: maintenance/join.sh rotate-done $me" >&2
    ;;

rotate-done)
    [[ $# -eq 2 ]] || die "usage: rotate-done <name>"
    name_ok "$2"
    [[ -f $TLS/peers/$2.next.crt ]] || die "no key change of $2 accepted here"
    mv "$TLS/peers/$2.next.crt" "$TLS/peers/$2.crt"
    "$FED" tls rebuild >/dev/null 2>&1 || die "tls rebuild failed"
    restart_proxy
    echo "join: $2's new certificate is now the only one trusted for it." >&2
    ;;

status)
    shopt -s nullglob
    for c in "$J"/*.card.json; do
        n=$(basename "$c" .card.json)
        trusted=no member=no peer=no
        [[ -f $TLS/peers/$n.crt ]] && trusted=yes
        grep -q "name => <<\"$n\">>" "$FEDDIR/members.config" 2>/dev/null && member=yes
        grep -q "name => <<\"$n\">>" "$FEDDIR/peers.config" 2>/dev/null && peer=yes
        echo "$n  $(jget "$c" url)  trusted:$trusted member:$member peer:$peer"
    done
    curl -sf -m 10 http://127.0.0.1:18002/federation 2>/dev/null | python3 -c "
import json, sys
for p in json.load(sys.stdin).get('peers', []): print('  link %s: %s' % (p.get('name'), p.get('status')))" || true
    ;;

leave)
    [[ $# -eq 2 ]] || die "usage: leave <name>"
    name_ok "$2"
    tty_needed "leave"
    read -r -p "End the link with $2 on this side (its token, its certificate, the peer)? Type its name: " typed
    [[ $typed == "$2" ]] || die "not confirmed: nothing changed"
    "$FED" member remove "$2" >/dev/null 2>&1 || true
    "$FED" tls untrust "$2" >/dev/null 2>&1 || true
    rm -f "$TLS/peers/$2.owner.json"
    "$FED" peer remove "$2" >/dev/null 2>&1 || true
    rm -f "$J/$2.card.json"
    restart_proxy
    echo "join: $2 can no longer reach this node, and this node no longer sends it work." >&2
    ;;

*)
    sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
