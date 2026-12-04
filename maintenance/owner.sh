#!/usr/bin/env bash
# The owner's key: for the owner's own acts, apart from the node's key
# (docs/OWNER-KEY.md).
#
# The node's key (vllm_proxy_otp/federation/tls/node.key) must stay usable
# without a person: the gate and vllm-proxy make TLS with it. So anything
# working as the node's account could sign with it. The owner key is
# encrypted with a passphrase only the owner knows: what it signs, the owner
# signed.
#
#   maintenance/owner.sh init "<owner's name>"
#       makes the owner key (asks for a passphrase twice), and the binding: a
#       public statement, signed by the node's key AND the owner key, that
#       this owner key belongs to this node's owner
#       (vllm_proxy_otp/federation/owner/owner.json; partners pin it at join)
#   maintenance/owner.sh adopt "<owner's name>" <encrypted key PEM> <owner signature>
#       an owner key made in the owner's browser (the dashboard), already
#       encrypted with the owner's passphrase; the signature is the owner key's
#       over the binding. Checks both, keeps the key, signs the binding with
#       the node's key.
#   maintenance/owner.sh show
#       the binding: the owner, the owner key's fingerprint
#   maintenance/owner.sh verify <owner.json> <the node's certificate>
#       checks a binding (both signatures)
#   maintenance/owner.sh pin <name> <their owner.json>
#       for a node joined before owner keys: checks its binding against the
#       certificate pinned here, asks for the owner key's fingerprint read out
#       by its owner, and pins it (tls/peers/<name>.owner.json)
#
# Scripts sign with it through owner_sign (sourced): it asks for the
# passphrase in the terminal, every time.
#   OWNER_KEY  default ~/.config/fvllmp/owner.key
set -euo pipefail

OWNER_KEY=${OWNER_KEY:-$HOME/.config/fvllmp/owner.key}
_odie() { echo "owner: $*" >&2; exit 1; }

# owner_pub_fp <public key PEM file>: SHA-256 of the key's DER, lowercase hex.
owner_pub_fp() { openssl pkey -pubin -in "$1" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1; }

# owner_sign <message>: base64 signature with the owner key; the passphrase
# is asked in the terminal (openssl reads it from /dev/tty).
#
# FVLLMP_OWNER_SIGNATURE: a signature the owner made elsewhere - in the
# owner's dashboard, in the browser, with the passphrase that never leaves it
# (docs/OWNER-KEY.md). Used only if it verifies, for exactly this message,
# with this node's owner key; it then stands for the passphrase prompt.
owner_sign() {
    if [[ -n ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
        local b=${OWNER_BINDING:-vllm_proxy_otp/federation/owner/owner.json} p
        [[ -f $b ]] || _odie "no owner binding ($b)"
        p=$(mktemp)
        python3 -c 'import json,sys; sys.stdout.write(json.load(open(sys.argv[1]))["owner_pub"])' "$b" > "$p"
        if owner_verify "$p" "$1" "$FVLLMP_OWNER_SIGNATURE"; then
            rm -f "$p"; printf '%s' "$FVLLMP_OWNER_SIGNATURE"; return 0
        fi
        rm -f "$p"; _odie "the owner's signature does not check for this act"
    fi
    [[ -f $OWNER_KEY ]] || _odie "no owner key ($OWNER_KEY): maintenance/owner.sh init"
    [[ -t 0 ]] || _odie "the owner key needs its passphrase: run it in a terminal"
    printf '%s' "$1" | openssl dgst -sha256 -sign "$OWNER_KEY" | base64 -w0
}

# owner_signed: the owner's act comes with a signature made elsewhere (no
# terminal needed: the signature is the owner's consent).
owner_signed() { [[ -n ${FVLLMP_OWNER_SIGNATURE:-} ]]; }

# owner_verify <public key PEM file> <message> <base64 signature>
owner_verify() {
    printf '%s' "$2" | openssl dgst -sha256 -verify "$1" -signature <(printf '%s' "$3" | base64 -d) >/dev/null 2>&1
}

# Sourced by the other scripts: only the functions above.
[[ ${BASH_SOURCE[0]} != "$0" ]] && return 0

cd "$(dirname "$0")/.."
TLS=vllm_proxy_otp/federation/tls
OD=vllm_proxy_otp/federation/owner
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
jget() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); sys.stdout.write(v if isinstance(v, str) else json.dumps(v))' "$1" "$2"; }

binding_ok() {   # <owner.json> <node cert>
    local t; t=$(mktemp)
    jget "$1" owner_pub > "$t"
    local fp; fp=$(owner_pub_fp "$t")
    local msg; msg="fvllmp-owner|$(jget "$1" node)|$(jget "$1" owner)|$fp"
    [[ $fp == "$(jget "$1" owner_sha256)" ]] \
      && owner_verify "$t" "$msg" "$(jget "$1" owner_signature)" \
      && owner_verify <(openssl x509 -in "$2" -pubkey -noout) "$msg" "$(jget "$1" node_signature)"
    local rc=$?; rm -f "$t"; return $rc
}

case "${1:-}" in
init)
    [[ $# -eq 2 && -n $2 ]] || _odie "usage: init \"<owner's name>\""
    me=$(get_env FEDERATION_NAME || true); [[ -n $me ]] || _odie "no FEDERATION_NAME in .env"
    [[ -f $TLS/node.key ]] || _odie "this node has no key yet: maintenance/federation.sh tls init"
    [[ ! -f $OWNER_KEY ]] || _odie "an owner key exists already ($OWNER_KEY)"
    [[ -t 0 ]] || _odie "the passphrase is the owner's: run it in a terminal"
    mkdir -p "$(dirname "$OWNER_KEY")" "$OD"; chmod 700 "$(dirname "$OWNER_KEY")"
    echo "Choose a passphrase for your owner key. Only you should know it; it is asked for every act you sign."
    ( umask 077; openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -aes-256-cbc -out "$OWNER_KEY" ) \
        || _odie "no owner key made"
    pub=$(mktemp)
    echo "Again, to make the binding:"
    openssl pkey -in "$OWNER_KEY" -pubout -out "$pub" || { rm -f "$OWNER_KEY" "$pub"; _odie "wrong passphrase: no owner key kept"; }
    fp=$(owner_pub_fp "$pub")
    msg="fvllmp-owner|$me|$2|$fp"
    echo "And once more, to sign it:"
    osig=$(owner_sign "$msg")
    nsig=$(printf '%s' "$msg" | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
    python3 - "$OD/owner.json" "$me" "$2" "$pub" "$fp" "$osig" "$nsig" <<'PY'
import json, sys
out, node, owner, pub, fp, osig, nsig = sys.argv[1:]
open(out, "w").write(json.dumps({"fvllmp_owner": 1, "node": node, "owner": owner, "owner_pub": open(pub).read(),
                                 "owner_sha256": fp, "owner_signature": osig, "node_signature": nsig}, indent=2) + "\n")
PY
    chmod 644 "$OD/owner.json"; rm -f "$pub"
    binding_ok "$OD/owner.json" "$TLS/node.crt" || _odie "the binding does not check"
    echo "owner: $2 is the owner of $me; owner key $(sed 's/.\{4\}/& /g' <<<"$fp" | cut -c1-39)…" >&2
    echo "owner: keep the passphrase safe, and a copy of $OWNER_KEY (it is encrypted) somewhere only you can reach." >&2
    ;;
adopt)
    [[ $# -eq 4 && -n $2 && -f $3 ]] || _odie "usage: adopt \"<owner's name>\" <encrypted key PEM> <owner signature>"
    me=$(get_env FEDERATION_NAME || true); [[ -n $me ]] || _odie "no FEDERATION_NAME in .env"
    [[ -f $TLS/node.key ]] || _odie "this node has no key yet"
    [[ ! -f $OWNER_KEY ]] || _odie "an owner key exists already ($OWNER_KEY)"
    grep -q -- "-----BEGIN ENCRYPTED PRIVATE KEY-----" "$3" || _odie "the owner key must come encrypted with the owner's passphrase"
    pub=$(mktemp)
    # The public half travels beside it, as the browser made it.
    [[ -f ${3%.pem}.pub.pem ]] && cp "${3%.pem}.pub.pem" "$pub" || _odie "no public key beside the key (${3%.pem}.pub.pem)"
    fp=$(owner_pub_fp "$pub")
    msg="fvllmp-owner|$me|$2|$fp"
    owner_verify "$pub" "$msg" "$4" || { rm -f "$pub"; _odie "the owner's signature over the binding does not check"; }
    mkdir -p "$(dirname "$OWNER_KEY")" "$OD"; chmod 700 "$(dirname "$OWNER_KEY")"
    ( umask 077; cp "$3" "$OWNER_KEY" )
    nsig=$(printf '%s' "$msg" | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
    python3 - "$OD/owner.json" "$me" "$2" "$pub" "$fp" "$4" "$nsig" <<'PY'
import json, sys
out, node, owner, pub, fp, osig, nsig = sys.argv[1:]
open(out, "w").write(json.dumps({"fvllmp_owner": 1, "node": node, "owner": owner, "owner_pub": open(pub).read(),
                                 "owner_sha256": fp, "owner_signature": osig, "node_signature": nsig}, indent=2) + "\n")
PY
    chmod 644 "$OD/owner.json"; rm -f "$pub"
    binding_ok "$OD/owner.json" "$TLS/node.crt" || _odie "the binding does not check"
    echo "owner: $2 is the owner of $me; owner key $(cut -c1-16 <<<"$fp")…" >&2
    ;;
show)
    [[ -f $OD/owner.json ]] || _odie "no owner key yet: maintenance/owner.sh init \"<your name>\""
    echo "$(jget "$OD/owner.json" owner), owner of $(jget "$OD/owner.json" node)"
    echo "owner key $(jget "$OD/owner.json" owner_sha256)"
    binding_ok "$OD/owner.json" "$TLS/node.crt" && echo "binding: ok" || { echo "binding: DOES NOT CHECK"; exit 1; }
    ;;
pin|pin-inspect)
    # pin-inspect: the same checks, nothing changed; prints the owner and the
    # message the owner's consent signs (FVLLMP_AT). For the dashboard.
    mode=$1
    [[ $# -eq 3 && -f $3 ]] || _odie "usage: $mode <name> <their owner.json>"
    [[ $2 =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || _odie "node name: $2"
    [[ -f $TLS/peers/$2.crt ]] || _odie "$2 is not a node trusted here"
    [[ $(jget "$3" node) == "$2" ]] || _odie "that binding is for $(jget "$3" node), not $2"
    binding_ok "$3" "$TLS/peers/$2.crt" || _odie "the binding does not check against the certificate pinned here for $2"
    ofp=$(jget "$3" owner_sha256)
    me=$(get_env FEDERATION_NAME || true)
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    consent="fvllmp-pin-owner|$me|$2|$ofp|$at"
    if [[ $mode == pin-inspect ]]; then
        python3 -c 'import json,sys; print(json.dumps(dict(zip(["node","owner","owner_sha256","at","message"], sys.argv[1:]))))' \
            "$2" "$(jget "$3" owner)" "$ofp" "$at" "$consent"
        exit 0
    fi
    owner_signed || [[ -t 0 ]] || _odie "pinning is the owner's decision: run it in a terminal"
    echo "  $2's owner: $(jget "$3" owner)"
    echo "  owner key fingerprint: $(sed 's/.\{4\}/& /g' <<<"$ofp")"
    if [[ -n ${FVLLMP_TYPED:-} ]]; then typed=$FVLLMP_TYPED
    else read -r -p "Type the first 20 characters (five groups of four) $2's owner read out to you: " typed; fi
    # 20 hex characters (80 bits): 8 (32 bits) could be matched by a made-up key in about 2^32 tries
    [[ $(tr -d ' ' <<<"$typed" | tr 'A-F' 'a-f') == "${ofp:0:20}" ]] || _odie "not the same: nothing pinned"
    if [[ -f $OD/owner.json ]]; then
        owner_sign "$consent" >/dev/null || _odie "the owner's consent is not signed: nothing pinned"
    fi
    cp "$3" "$TLS/peers/$2.owner.json"; chmod 644 "$TLS/peers/$2.owner.json"
    echo "owner: $2's owner key is pinned here; a key change of $2 now needs it." >&2
    ;;
verify)
    [[ $# -eq 3 ]] || _odie "usage: verify <owner.json> <node certificate>"
    binding_ok "$2" "$3" && echo "ok" || { echo "does not check"; exit 1; }
    ;;
*)
    sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
