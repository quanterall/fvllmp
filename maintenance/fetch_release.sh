#!/usr/bin/env bash
# Fetch the FVLLMP release a node passes on, and check it (MANIFEST.md,
# principle 8; docs/RELEASE-SHARING.md). For a machine that wants to join:
# read this script first, it is short.
#
#   bash fetch.sh https://<node>:8403 [directory]
#
# Downloads the node's current release (resuming what is already there),
# then checks every file and every endorsement (release.sh verify). The
# node's TLS certificate is self-signed, so the download itself is not
# trusted: the endorsements are. Compare each endorsing node's fingerprint
# with what its owner reads out to you, for at least two of them, before
# you install.
set -euo pipefail
url=${1:?usage: bash fetch.sh https://<node>:8403 [directory]}
url=${url%/}
idx=$(curl -fsSk --max-time 30 "$url/release/current/index.json") || { echo "fetch: no release at $url" >&2; exit 1; }
name=$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["release"])' <<<"$idx")
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || { echo "fetch: an odd release name: $name" >&2; exit 1; }
dest=${2:-$name}
mkdir -p "$dest"
python3 -c 'import json,sys; print("\n".join(json.loads(sys.stdin.read())["files"]))' <<<"$idx" | while read -r f; do
    [[ $f =~ ^[A-Za-z0-9._/-]+$ && $f != *..* ]] || { echo "fetch: an odd file name: $f" >&2; exit 1; }
    mkdir -p "$dest/$(dirname "$f")"
    echo "fetch: $f" >&2
    curl -fsSk -C - --retry 5 -o "$dest/$f" "$url/release/current/$f" || [[ $? -eq 33 ]] \
        || { echo "fetch: $f failed; run again to resume" >&2; exit 1; }
done
echo >&2
# Checked here, by this script, not by anything downloaded: the files against
# SHA256SUMS, and every endorsement's signature with its own certificate (the
# same message maintenance/release.sh endorse signs).
( cd "$dest" && sha256sum --quiet -c SHA256SUMS ) || { echo "fetch: files do NOT match their checksums: do not install" >&2; exit 1; }
echo "fetch: files match their checksums" >&2
jget() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); sys.stdout.write(v if isinstance(v, str) else json.dumps(v))' "$1" "$2"; }
fpr() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f'; }
sums=$(sha256sum < "$dest/SHA256SUMS" | cut -d' ' -f1)
good=0 bad=0
for e in "$dest"/endorsements/*.json; do
    [[ -f $e ]] || continue
    node=$(jget "$e" node); tmp=$(mktemp); jget "$e" cert > "$tmp"
    cfp=$(fpr "$tmp" 2>/dev/null || echo "?")
    cn=$(openssl x509 -in "$tmp" -noout -subject -nameopt multiline 2>/dev/null | sed -n 's/^ *commonName *= *//p')
    if [[ $cfp == "$(jget "$e" cert_sha256)" && $cn == "$node" ]] && printf 'fvllmp-release|%s|%s|%s|%s|%s|%s' \
           "$(jget "$dest/RELEASE.json" version)" "$(jget "$dest/RELEASE.json" commit)" "$sums" \
           "$(jget "$dest/RELEASE.json" charter_hash)" "$node" "$(jget "$e" at)" \
         | openssl dgst -sha256 -verify <(openssl x509 -in "$tmp" -pubkey -noout) \
                   -signature <(jget "$e" signature | base64 -d) >/dev/null 2>&1; then
        owner=""
        if python3 -c 'import json,sys; sys.exit(0 if "owner_signature" in json.load(open(sys.argv[1])) else 1)' "$e"; then
            b=$(mktemp); p=$(mktemp)
            python3 -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["owner_binding"], open(sys.argv[2], "w"))' "$e" "$b"
            jget "$b" owner_pub > "$p"
            ofp=$(openssl pkey -pubin -in "$p" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
            bm="fvllmp-owner|$(jget "$b" node)|$(jget "$b" owner)|$ofp"
            em=$(printf 'fvllmp-release|%s|%s|%s|%s|%s|%s' "$(jget "$dest/RELEASE.json" version)" "$(jget "$dest/RELEASE.json" commit)" \
                 "$sums" "$(jget "$dest/RELEASE.json" charter_hash)" "$node" "$(jget "$e" at)")
            if [[ $(jget "$b" node) == "$node" && $ofp == "$(jget "$b" owner_sha256)" ]] \
               && printf '%s' "$bm" | openssl dgst -sha256 -verify "$p" -signature <(jget "$b" owner_signature | base64 -d) >/dev/null 2>&1 \
               && printf '%s' "$bm" | openssl dgst -sha256 -verify <(openssl x509 -in "$tmp" -pubkey -noout) -signature <(jget "$b" node_signature | base64 -d) >/dev/null 2>&1 \
               && printf '%s' "$em" | openssl dgst -sha256 -verify "$p" -signature <(jget "$e" owner_signature | base64 -d) >/dev/null 2>&1; then
                owner=", owner $(jget "$b" owner)"
            else
                owner="BAD"
            fi
            rm -f "$b" "$p"
        fi
        if [[ $owner == BAD ]]; then
            echo "  INVALID owner signature claiming $node" >&2; bad=$((bad + 1))
        else
            echo "  endorsed by $node$owner, certificate $(sed 's/.\{4\}/& /g' <<<"$cfp")" >&2
            good=$((good + 1))
        fi
    else
        echo "  INVALID endorsement claiming $node" >&2; bad=$((bad + 1))
    fi
    rm -f "$tmp"
done
[[ $bad -eq 0 ]] || { echo "fetch: an endorsement does not check: do not install" >&2; exit 1; }
[[ $good -gt 0 ]] || { echo "fetch: nobody endorsed this release: do not install" >&2; exit 1; }
echo >&2
echo "fetch: $dest, charter $(jget "$dest/RELEASE.json" charter_hash | cut -c1-12)…, $good endorsement(s)." >&2
echo "fetch: before installing, call the owners of at least two endorsing nodes and compare the fingerprints above." >&2
