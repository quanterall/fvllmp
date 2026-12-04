#!/usr/bin/env bash
# A release's endorsements: which nodes vouch for it (MANIFEST.md, principle
# 8; docs/RELEASE-SHARING.md). No central signer: a release is trusted
# because several independent owners checked it and signed it with their
# node's key, the key their partners pinned and confirmed by voice.
#
#   maintenance/release.sh endorse <release dir>
#       this node's owner vouches for the release: its files match its
#       checksums, it carries a charter version this owner accepted, and this
#       node's latest L1 suite run (tests/l1/results) is a whole run (every
#       section, not --only), at most 48 hours old, with no failure. Writes <release dir>/endorsements/<node>.json, with
#       this node's certificate, so anyone can check it.
#   maintenance/release.sh serve <release dir>
#       this node passes the release on: it must be one this node endorsed,
#       in the releases directory (FVLLMP_RELEASES_DIR, default
#       ~/fvllmp-releases). Points current at it, writes its index for
#       fetch.sh, and switches on the gate's read-only server (:8403).
#   With an owner key (maintenance/owner.sh), endorse asks for its passphrase
#   and the endorsement carries the owner's signature and binding.
#   maintenance/release.sh message <release dir>
#       what an endorsement by this node would sign now (FVLLMP_AT fixes the
#       time): for the owner's dashboard, which signs it in the browser
#   maintenance/release.sh collect <release dir>
#       fetches the partners' endorsements of the same release from their
#       :8403 (each partner's gate address in peers.config), keeps the ones
#       that verify, and refreshes the index when it is served
#   maintenance/release.sh verify <release dir>
#       checks the files and every endorsement; lists who endorsed it, with
#       each node's certificate fingerprint, to compare with what its owner
#       reads out. Exit 1 if a file or an endorsement does not check.
set -euo pipefail
cd "$(dirname "$0")/.."

TLS=vllm_proxy_otp/federation/tls
CHDIR=vllm_proxy_otp/federation/charter
die() { echo "release: $*" >&2; exit 1; }
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f'; }
jget() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); sys.stdout.write(v if isinstance(v, str) else json.dumps(v))' "$1" "$2"; }

files_ok() {   # the release's files against its SHA256SUMS (endorsements are not in it)
    [[ -f $1/SHA256SUMS && -f $1/RELEASE.json ]] || die "$1 is not a release with RELEASE.json"
    ( cd "$1" && sha256sum --quiet -c SHA256SUMS ) >/dev/null 2>&1
}
message() {    # what an endorsement signs
    printf 'fvllmp-release|%s|%s|%s|%s|%s|%s' "$(jget "$1/RELEASE.json" version)" "$(jget "$1/RELEASE.json" commit)" \
        "$(sha256sum < "$1/SHA256SUMS" | cut -d' ' -f1)" "$(jget "$1/RELEASE.json" charter_hash)" "$2" "$3"
}

# owner_checks <endorsement> <its cert file> <release> <node>: "" when the
# endorsement has no owner signature; ", owner <name> (key …)" when the
# binding (node key + owner key) and the owner's signature check; fails else.
owner_checks() {
    python3 -c 'import json,sys; e=json.load(open(sys.argv[1])); sys.exit(0 if "owner_signature" in e else 1)' "$1" || return 0
    local b p ok=1; b=$(mktemp); p=$(mktemp)
    python3 -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["owner_binding"], open(sys.argv[2], "w"))' "$1" "$b"
    jget "$b" owner_pub > "$p"
    local ofp; ofp=$(openssl pkey -pubin -in "$p" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
    local bm; bm="fvllmp-owner|$(jget "$b" node)|$(jget "$b" owner)|$ofp"
    if [[ $(jget "$b" node) == "$4" && $ofp == "$(jget "$b" owner_sha256)" ]] \
       && printf '%s' "$bm" | openssl dgst -sha256 -verify "$p" -signature <(jget "$b" owner_signature | base64 -d) >/dev/null 2>&1 \
       && printf '%s' "$bm" | openssl dgst -sha256 -verify <(openssl x509 -in "$2" -pubkey -noout) -signature <(jget "$b" node_signature | base64 -d) >/dev/null 2>&1 \
       && message "$3" "$4" "$(jget "$1" at)" | openssl dgst -sha256 -verify "$p" -signature <(jget "$1" owner_signature | base64 -d) >/dev/null 2>&1; then
        ok=0; echo ", owner $(jget "$b" owner) (owner key $(cut -c1-16 <<<"$ofp")…)"
    fi
    rm -f "$b" "$p"; return $ok
}

# only_endorsement_ok <dir> <node>: that one endorsement checks against the
# release description and sums in <dir> (prints its owner part).
only_endorsement_ok() {
    local e=$1/endorsements/$2.json t; t=$(mktemp)
    jget "$e" cert > "$t"
    local cfp; cfp=$(fp "$t" 2>/dev/null || echo "?")
    local cn; cn=$(openssl x509 -in "$t" -noout -subject -nameopt multiline 2>/dev/null | sed -n 's/^ *commonName *= *//p')
    if [[ $(jget "$e" node) == "$2" && $cfp == "$(jget "$e" cert_sha256)" && $cn == "$2" ]] \
       && message "$1" "$2" "$(jget "$e" at)" | openssl dgst -sha256 -verify <(openssl x509 -in "$t" -pubkey -noout) \
              -signature <(jget "$e" signature | base64 -d) >/dev/null 2>&1 \
       && o=$(owner_checks "$e" "$t" "$1" "$2"); then
        rm -f "$t"; printf '%s' "$o"; return 0
    fi
    rm -f "$t"; return 1
}

case "${1:-}" in
endorse)
    [[ $# -eq 2 && -d $2 ]] || die "usage: endorse <release dir>"
    rel=$(cd "$2" && pwd)
    me=$(get_env FEDERATION_NAME || true); [[ -n $me ]] || die "no FEDERATION_NAME in .env"
    [[ -f $TLS/node.key && -f $TLS/node.crt ]] || die "this node has no certificate"
    files_ok "$rel" || die "the release's files do not match its checksums: copy it again"
    ch=$(jget "$rel/RELEASE.json" charter_hash)
    # Its charter is accepted here, or follows a version accepted here
    # without weakening the core (charter_chain.py, on the charter in the
    # release's own source): a release that carries a draft not accepted yet
    # (2026-11-21: version 2), never a weakened or foreign charter.
    chnote="accepted here"
    if [[ ! -f $CHDIR/accepted/$ch.json ]]; then
        ctmp=$(mktemp -d)
        tar -xzf "$rel/source.tar.gz" -C "$ctmp" --wildcards '*docs/charter/*' 2>/dev/null \
            || { rm -rf "$ctmp"; die "the release carries charter ${ch:0:12}…, not accepted here, and its source has no charter to check"; }
        cd_rel=$(dirname "$(find "$ctmp" -path '*docs/charter/charter.json' | head -1)")
        why=$(python3 maintenance/charter_chain.py "$cd_rel" "$CHDIR" 2>&1) \
            || { rm -rf "$ctmp"; die "the release carries charter ${ch:0:12}…, which this node's owner has not accepted and which does not follow a version accepted here: $why"; }
        [[ $(python3 -c "import sys; sys.path.insert(0, 'maintenance'); import charter_chain as c; print(c.charter_hash(sys.argv[1]))" "$cd_rel") == "$ch" ]] \
            || { rm -rf "$ctmp"; die "the charter in the release's source is not the one RELEASE.json names"; }
        rm -rf "$ctmp"
        chnote="not accepted here yet; it follows a version accepted here (${why})"
    fi
    last=$(ls -t tests/l1/results/l1-*.json 2>/dev/null | head -1)
    [[ -n $last ]] || die "no L1 suite run on this node (python3 tests/l1/l1_suite.py)"
    python3 - "$last" <<'PY' || die "this node's latest L1 suite run ($last) is not a whole run under 48 hours old without failure: python3 tests/l1/l1_suite.py"
import json, os, sys, time
r = json.load(open(sys.argv[1]))
fresh = time.time() - os.path.getmtime(sys.argv[1]) < 48 * 3600
whole = {x.get("section") for x in r.get("results", [])} >= set("ABCDEFG")   # not a run with --only
sys.exit(0 if fresh and whole and r.get("counts", {}).get("FAIL", 1) == 0 else 1)
PY
    binding=vllm_proxy_otp/federation/owner/owner.json
    if [[ -n ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
        # From the owner's dashboard: the owner's signature is the consent.
        [[ -f $binding ]] || die "a signature from the dashboard needs an owner key"
    else
        [[ -t 0 ]] || die "endorsing is the owner's own act: run it in a terminal"
    fi
    echo "  release:  $(jget "$rel/RELEASE.json" version) (commit $(jget "$rel/RELEASE.json" commit | cut -c1-12))"
    echo "  charter:  ${ch:0:12}… ($chnote)"
    echo "  files:    match their checksums"
    echo "  L1 suite: $(basename "$last"), no failure"
    if [[ -z ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
        read -r -p "Endorse it with this node's key ($me)? Type endorse: " typed
        [[ $typed == endorse ]] || die "not endorsed"
    fi
    at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    sig=$(message "$rel" "$me" "$at" | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
    # With an owner key (maintenance/owner.sh), the owner signs too: the
    # node's key alone cannot endorse for them.
    osig=""
    if [[ -f $binding ]]; then
        source maintenance/owner.sh
        osig=$(owner_sign "$(message "$rel" "$me" "$at")") || die "not endorsed: the owner key did not sign (passphrase?)"
    fi
    mkdir -p "$rel/endorsements"
    python3 - "$rel/endorsements/$me.json" "$me" "$at" "$sig" "$TLS/node.crt" "$(fp "$TLS/node.crt")" "$(basename "$last")" "$osig" "$binding" <<'PY'
import json, os, sys
out, node, at, sig, crt, fp, l1, osig, binding = sys.argv[1:]
e = {"fvllmp_endorsement": 1, "node": node, "at": at, "cert": open(crt).read(),
     "cert_sha256": fp, "l1_run": l1, "signature": sig}
if osig:
    e["owner_signature"] = osig
    e["owner_binding"] = json.load(open(binding))
open(out, "w").write(json.dumps(e, indent=2) + "\n")
PY
    chmod 644 "$rel/endorsements/$me.json"
    echo "release: endorsed by $me ($rel/endorsements/$me.json)" >&2
    ;;

serve)
    [[ $# -eq 2 && -d $2 ]] || die "usage: serve <release dir>"
    rel=$(cd "$2" && pwd)
    me=$(get_env FEDERATION_NAME || true); [[ -n $me ]] || die "no FEDERATION_NAME in .env"
    # The releases directory: FVLLMP_RELEASES_DIR (environment or .env), else
    # ~/fvllmp-releases. (An empty name must not mean "here": cd "" stays put.)
    want=${FVLLMP_RELEASES_DIR:-$(get_env FVLLMP_RELEASES_DIR || true)}
    want=${want:-$HOME/fvllmp-releases}
    base=$(cd "$want" 2>/dev/null && pwd || true)
    [[ -n $base && $(dirname "$rel") == "$base" ]] || die "the release must be in the releases directory ($base)"
    [[ -f $rel/endorsements/$me.json ]] || die "this node has not endorsed it: maintenance/release.sh endorse $rel"
    "$0" verify "$rel" >/dev/null || die "it does not verify: maintenance/release.sh verify $rel"
    # The index fetch.sh follows: every file of the release, and the endorsements.
    python3 - "$rel" <<'PY'
import json, os, sys
rel = sys.argv[1]
files = [l.split(None, 1)[1].strip() for l in open(os.path.join(rel, "SHA256SUMS")) if l.strip()]
ends = sorted("endorsements/" + f for f in os.listdir(os.path.join(rel, "endorsements")) if f.endswith(".json"))
json.dump({"release": os.path.basename(rel), "files": ["SHA256SUMS"] + files + ends}, open(os.path.join(rel, "index.json"), "w"), indent=1)
PY
    chmod 644 "$rel/index.json"
    ln -sfn "$(basename "$rel")" "$base/current"
    cp maintenance/fetch_release.sh "$base/fetch.sh"; chmod 644 "$base/fetch.sh"
    if [[ ! -f ui_gate/servers/release-share.conf ]]; then
        cp ui_gate/servers/release-share.conf.off ui_gate/servers/release-share.conf
    fi
    if [[ ${FVLLMP_NO_RELOAD:-0} != 1 ]] && docker ps --format '{{.Names}}' | grep -qx ui-gate; then
        docker exec ui-gate test -d /srv/release \
            || die "ui-gate predates the release mount: docker compose up -d --no-deps ui-gate, then serve again"
        docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -t -q && docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -s reload
    fi
    host=$(get_env FVLLMP_HOST || echo "<this node>")
    echo "release: $me passes on $(basename "$rel"): https://$host:8403/release/current/ (fetch.sh: https://$host:8403/release/fetch.sh)" >&2
    ;;

message)
    [[ $# -eq 2 && -d $2 ]] || die "usage: message <release dir>"
    rel=$(cd "$2" && pwd)
    me=$(get_env FEDERATION_NAME || true); [[ -n $me ]] || die "no FEDERATION_NAME in .env"
    message "$rel" "$me" "${FVLLMP_AT:?FVLLMP_AT: the time the endorsement will carry}"
    ;;

collect)
    [[ $# -eq 2 && -d $2 ]] || die "usage: collect <release dir>"
    rel=$(cd "$2" && pwd)
    version=$(jget "$rel/RELEASE.json" version)
    peers=vllm_proxy_otp/federation/peers.config
    [[ -f $peers ]] || die "no partners (no peers.config)"
    mkdir -p "$rel/endorsements"
    got=0
    while read -r name host; do
        [[ -n $name ]] || continue
        tmp=$(mktemp -d)
        # Its release address: from the card accepted at joining, else its gate host.
        card=vllm_proxy_otp/federation/join/$name.card.json
        base=$( [[ -f $card ]] && jget "$card" release_url || true )
        base=${base:-https://$host:8403/release/current}
        if curl -fsSk --max-time 20 -o "$tmp/RELEASE.json" "$base/RELEASE.json" \
           && [[ $(jget "$tmp/RELEASE.json" version) == "$version" ]] \
           && curl -fsSk --max-time 20 -o "$tmp/index.json" "$base/index.json"; then
            for e in $(python3 -c 'import json,sys; print("\n".join(f for f in json.load(open(sys.argv[1]))["files"] if f.startswith("endorsements/")))' "$tmp/index.json"); do
                n=$(basename "$e" .json)
                [[ $n =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || continue
                curl -fsSk --max-time 20 -o "$tmp/$n.json" "$base/$e" || continue
                # Keep it only if it checks for this release (our own description
                # and sums), and is not older than the one held here.
                rm -rf "$tmp/check"; mkdir -p "$tmp/check/endorsements"
                cp "$rel/RELEASE.json" "$rel/SHA256SUMS" "$tmp/check/"
                cp "$tmp/$n.json" "$tmp/check/endorsements/"
                if v=$(only_endorsement_ok "$tmp/check" "$n"); then
                    if [[ ! -f $rel/endorsements/$n.json ]] || [[ $(jget "$tmp/$n.json" at) > $(jget "$rel/endorsements/$n.json" at) ]]; then
                        cp "$tmp/$n.json" "$rel/endorsements/$n.json"; chmod 644 "$rel/endorsements/$n.json"
                        echo "release: from $name: $n's endorsement$v" >&2; got=$((got + 1))
                    fi
                fi
            done
        else
            echo "release: $name serves another release, or none, at $base" >&2
        fi
        rm -rf "$tmp"
    done < <(sed -n 's/.*name => <<"\([^"]*\)">>, url => <<"https\?:\/\/\([^:"\/]*\).*/\1 \2/p' "$peers")
    echo "release: $got endorsement(s) collected" >&2
    if [[ $(readlink "$(dirname "$rel")/current" 2>/dev/null) == "$(basename "$rel")" ]]; then
        "$0" serve "$rel"
    fi
    ;;

verify)
    [[ $# -eq 2 && -d $2 ]] || die "usage: verify <release dir>"
    rel=$(cd "$2" && pwd)
    rc=0
    if files_ok "$rel"; then echo "files: match their checksums"; else echo "files: DO NOT match their checksums"; rc=1; fi
    echo "release $(jget "$rel/RELEASE.json" version), commit $(jget "$rel/RELEASE.json" commit | cut -c1-12), charter $(jget "$rel/RELEASE.json" charter_hash | cut -c1-12)…"
    n=0
    shopt -s nullglob
    for e in "$rel"/endorsements/*.json; do
        node=$(jget "$e" node); tmp=$(mktemp)
        jget "$e" cert > "$tmp"
        cfp=$(fp "$tmp" 2>/dev/null || echo "?")
        cn=$(openssl x509 -in "$tmp" -noout -subject -nameopt multiline 2>/dev/null | sed -n 's/^ *commonName *= *//p')
        if [[ $cfp == "$(jget "$e" cert_sha256)" && $cn == "$node" ]] \
           && message "$rel" "$node" "$(jget "$e" at)" \
              | openssl dgst -sha256 -verify <(openssl x509 -in "$tmp" -pubkey -noout) \
                        -signature <(jget "$e" signature | base64 -d) >/dev/null 2>&1; then
            if owner_line=$(owner_checks "$e" "$tmp" "$rel" "$node"); then
                echo "  endorsed by $node, $(jget "$e" at), certificate $(sed 's/.\{4\}/& /g' <<<"$cfp" | cut -c1-39)…$owner_line"
                n=$((n + 1))
            else
                echo "  INVALID owner signature in $(basename "$e") (claims $node)"; rc=1
            fi
        else
            echo "  INVALID endorsement in $(basename "$e") (claims $node): not signed for this release by that certificate"
            rc=1
        fi
        rm -f "$tmp"
    done
    echo "$n valid endorsement(s). Compare each fingerprint with what that node's owner reads out to you."
    exit $rc
    ;;

*)
    sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
