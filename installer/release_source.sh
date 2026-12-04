#!/usr/bin/env bash
# FVLLMP's source on a node, from a release (installer stage 3; docs/LAB-NODE.md).
#
#   release_source.sh install <release dir> <repo>
#   release_source.sh upgrade <release dir> <repo>
#
# A lab node is installed from the release's source.tar.gz (no git): its
# files and their SHA-256 are recorded in <repo>/.fvllmp-files, the version
# in <repo>/.fvllmp-release. An upgrade:
#   - removes the files the new release no longer has (never others: the
#     node's own configuration, .env, certificates, state are not release
#     files and are not touched);
#   - writes the new release's files over the old;
#   - a release file changed on this node since it was installed is kept
#     beside it as <file>.local-<old version>, and named, before it is
#     replaced: nothing changed by hand disappears silently;
#   - <repo>/.fvllmp-release.previous keeps the version it came from.
# A repository that is a git checkout (DGX-A, DGX-B) is upgraded from the
# release's source.bundle instead: refused if tracked files were changed.
set -euo pipefail
mode=${1:?install|upgrade} REL=${2:?release dir} REPO=${3:?repo}
ver=$(cut -d' ' -f1 "$REL/VERSION"); commit=$(cut -d' ' -f2 "$REL/VERSION")
say() { echo "release_source: $*" >&2; }
list() {   # the release's files, relative, with their SHA-256: "sha  path"
    ( cd "$1" && find . -type f ! -path './.git/*' ! -name '.fvllmp-*' -printf '%P\n' | LC_ALL=C sort | while read -r f; do
          printf '%s  %s\n' "$(sha256sum < "$f" | cut -d' ' -f1)" "$f"; done )
}

if [[ $mode == upgrade && -d $REPO/.git ]]; then
    [[ -f $REL/source.bundle ]] || { say "no source.bundle in the release"; exit 1; }
    changed=$(git -C "$REPO" status --porcelain --untracked-files=no)
    [[ -z $changed ]] || { say "tracked files changed in $REPO (commit or stash them first):"; echo "$changed" >&2; exit 1; }
    git -C "$REPO" fetch -q "$REL/source.bundle" "+HEAD:refs/fvllmp/release"
    git -C "$REPO" checkout -q --detach "$commit"
    old=$(cat "$REPO/.fvllmp-release" 2>/dev/null || echo unknown)
    echo "$old" > "$REPO/.fvllmp-release.previous"; echo "$ver" > "$REPO/.fvllmp-release"
    say "$REPO: $old -> $ver (git $commit)"
    exit 0
fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
tar -xzf "$REL/source.tar.gz" -C "$tmp"
new=$tmp/dgx-spark
[[ -d $new ]] || { say "the release's source.tar.gz has no dgx-spark/"; exit 1; }
list "$new" > "$tmp/new.files"

case $mode in
install)
    [[ ! -e $REPO ]] || { say "$REPO exists: an upgrade, not an install"; exit 1; }
    mkdir -p "$(dirname "$REPO")"; cp -a "$new" "$REPO"
    cp "$tmp/new.files" "$REPO/.fvllmp-files"; echo "$ver" > "$REPO/.fvllmp-release"
    say "$REPO: $ver installed ($(wc -l < "$tmp/new.files") files)"
    ;;
upgrade)
    [[ -d $REPO ]] || { say "no $REPO to upgrade"; exit 1; }
    old=$(cat "$REPO/.fvllmp-release" 2>/dev/null || echo unknown)
    if [[ ! -f $REPO/.fvllmp-files ]]; then
        say "no list of $old's files in $REPO: nothing is removed, only written"
        : > "$tmp/old.files"
    else
        cp "$REPO/.fvllmp-files" "$tmp/old.files"
    fi
    kept=0 removed=0
    # Changed here since installed: kept beside, named.
    while read -r sha f; do
        [[ -f $REPO/$f ]] || continue
        if [[ $(sha256sum < "$REPO/$f" | cut -d' ' -f1) != "$sha" ]]; then
            new_sha=$(awk -v f="$f" '$2 == f {print $1}' "$tmp/new.files")
            if [[ $new_sha != "$(sha256sum < "$REPO/$f" | cut -d' ' -f1)" ]]; then
                cp -a "$REPO/$f" "$REPO/$f.local-$old"; kept=$((kept + 1))
                say "kept your change: $f -> $f.local-$old"
            fi
        fi
    done < "$tmp/old.files"
    # Gone in the new release: removed (only release files).
    comm -23 <(awk '{print $2}' "$tmp/old.files" | LC_ALL=C sort) <(awk '{print $2}' "$tmp/new.files" | LC_ALL=C sort) |
        while read -r f; do [[ -f $REPO/$f ]] && rm -f "$REPO/$f" && echo x; done > "$tmp/removed"
    removed=$(wc -l < "$tmp/removed")
    cp -a "$new/." "$REPO/"
    cp "$tmp/new.files" "$REPO/.fvllmp-files"
    echo "$old" > "$REPO/.fvllmp-release.previous"; echo "$ver" > "$REPO/.fvllmp-release"
    say "$REPO: $old -> $ver ($(wc -l < "$tmp/new.files") files, $removed removed, $kept local change(s) kept beside)"
    ;;
*) say "usage: release_source.sh install|upgrade <release dir> <repo>"; exit 2 ;;
esac
