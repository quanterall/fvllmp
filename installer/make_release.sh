#!/usr/bin/env bash
# Build an FVLLMP lab-node release on DGX-A (docs/LAB-NODE.md).
#
#   installer/make_release.sh [--ref origin/main] [--out ~/fvllmp-releases]
#
# A release is one directory, fvllmp-<date>-<commit>/, that a lab copies to its
# own DGX Spark and installs with `sudo bash install.sh ...`:
#
#   install.sh  models.lock  lab.env.template   the installer and what it reads
#   source.tar.gz                                FVLLMP at <ref> (git archive)
#   fed_tasks.tar.gz                             the task runner's release (its own Erlang runtime)
#   images/*.tar.zst  images.txt                 every image a lab node runs: ours built at <ref>,
#                                                the others as DGX-A runs them
#   source.bundle                                the full git history (git clone source.bundle)
#   RELEASE.json  VERSION  SHA256SUMS            what it is, and the charter version it carries
#   release.sh  endorsements/                    who vouches for it (not in SHA256SUMS)
#
# Models are not in it: each lab downloads them from Hugging Face at the
# commits pinned in models.lock. Nothing secret is in it.
set -euo pipefail

REF=origin/main
OUT="$HOME/fvllmp-releases"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref) REF="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        *) echo "usage: $0 [--ref <git ref>] [--out <dir>]" >&2; exit 2 ;;
    esac
done

REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"
git fetch -q origin 2>/dev/null || echo "make_release: no fetch (offline?); using the local $REF" >&2
# Resolved once: the release is exactly this commit, even if the ref moves meanwhile.
FULL=$(git rev-parse --verify "$REF^{commit}")
COMMIT=${FULL:0:10}
VERSION="fvllmp-$(date +%Y.%m.%d)-$COMMIT"
DEST="$OUT/$VERSION"
[[ -e "$DEST" ]] && { echo "make_release: $DEST exists" >&2; exit 1; }

# What a lab node runs (docs/LAB-NODE.md): the models, the embedder, the agent
# memory, pearl, vllm-proxy, the dashboard and the gate.
LAB_SERVICES=(vllm-server vllm-server-vision vllm-guard vllm-embedder
              falkordb mqtt mem0 letta-server letta lightrag lightrag-ui graphiti falkordb-browser
              codebase-memory trajrag openmemory-qdrant openmemory-mcp openmemory-ui
              vllm-proxy hybrid-memory-proxy pearl-erl stack-dashboard ui-gate)

TMP=$(mktemp -d)
WT="$TMP/src"
cleanup() { git -C "$REPO" worktree remove --force "$WT" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
git worktree add -q --detach "$WT" "$FULL"
mkdir -p "$DEST/images"

echo "make_release: $VERSION from $REF" >&2

# Source, exactly the commit.
git archive --format=tar --prefix=dgx-spark/ "$FULL" | gzip -n > "$DEST/source.tar.gz"

# Our images, built from that commit (the tags docker-compose.yml names);
# the others as pulled on this host.
DC=(docker compose --project-directory "$WT" -f "$WT/docker-compose.yml")
mapfile -t BUILT < <("${DC[@]}" config --format json 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)['services']
for s in sys.argv[1:]:
    if d[s].get('build'): print(s)" "${LAB_SERVICES[@]}")
"${DC[@]}" build -q "${BUILT[@]}" >/dev/null 2>&1 || { echo "make_release: docker compose build ${BUILT[*]} failed" >&2; exit 1; }
mapfile -t IMAGES < <("${DC[@]}" config --format json 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)['services']
print('\n'.join(sorted({d[s]['image'] for s in sys.argv[1:]})))" "${LAB_SERVICES[@]}")
# The task runner: an OTP release with its own runtime.
( cd "$WT/fed_tasks_otp" && rebar3 tar >/dev/null )
cp "$WT/fed_tasks_otp/_build/default/rel/fed_tasks/fed_tasks-"*.tar.gz "$DEST/fed_tasks.tar.gz"
( cd "$WT/owner_agent_otp" && rebar3 tar >/dev/null )
cp "$WT/owner_agent_otp/_build/default/rel/owner_agent/owner_agent-"*.tar.gz "$DEST/owner_agent.tar.gz"

for img in "${IMAGES[@]}"; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null
    arch=$(docker image inspect -f '{{.Architecture}}' "$img")
    [[ "$arch" == arm64 ]] || { echo "make_release: $img is $arch, not arm64" >&2; exit 1; }
    f="images/$(echo "$img" | tr '/:' '__').tar.zst"
    docker save "$img" | zstd -q -T0 -3 -o "$DEST/$f"
    echo "$img $f" >> "$DEST/images.txt"
    echo "make_release: $img -> $f ($(du -h "$DEST/$f" | cut -f1))" >&2
done

cp "$WT/installer/install.sh" "$WT/installer/models.lock" "$WT/installer/lab.env.template" \
   "$WT/installer/release_source.sh" "$WT/installer/env_merge.sh" "$DEST/"
cp "$WT/maintenance/release.sh" "$DEST/"
echo "$VERSION $FULL" > "$DEST/VERSION"
# The full history, so any node can go on without the code host (MANIFEST.md,
# principle 8): git clone source.bundle.
git -C "$WT" bundle create -q "$DEST/source.bundle" HEAD
# What the release is, and the charter version it carries.
CH=$(python3 -c "import sys; sys.path.insert(0, sys.argv[1]); import charter_chain as c; print(c.charter_hash(sys.argv[2]))" \
     "$WT/maintenance" "$WT/docs/charter")
# Its chain too (docs/charter/versions/*, oldest first, then the head): a
# release whose head is a draft nobody accepted yet still carries the versions
# owners did accept (release.sh endorse, join.sh accept).
python3 - "$DEST/RELEASE.json" "$VERSION" "$FULL" "$CH" "$WT/docs/charter" "$WT/maintenance" <<'PY'
import glob, json, os, sys, time
out, version, commit, ch, cdir, mdir = sys.argv[1:]
sys.path.insert(0, mdir)
import charter_chain as c
olds = sorted(glob.glob(os.path.join(cdir, "versions", "*", "charter.json")),
              key=lambda f: json.load(open(f)).get("version", 0))
chain = [c.charter_hash(os.path.dirname(f)) for f in olds] + [ch]
json.dump({"fvllmp_release": 1, "version": version, "commit": commit, "charter_hash": ch,
           "charter_version": json.load(open(os.path.join(cdir, "charter.json"))).get("version"),
           "charter_chain": chain, "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())},
          open(out, "w"), indent=2)
PY
# Endorsements (maintenance/release.sh endorse) are added later, outside the sums.
( cd "$DEST" && find . -type f ! -name SHA256SUMS ! -path './endorsements/*' -printf '%P\n' | sort | xargs sha256sum > SHA256SUMS )

echo "make_release: done, $(du -sh "$DEST" | cut -f1) in $DEST" >&2
echo "$DEST"
