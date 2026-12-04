#!/usr/bin/env bash
# The installer's upgrade pieces (installer/release_source.sh, env_merge.sh)
# in a scratch directory: no root, no Docker.
#
#   tests/installer/run.sh
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "  ok   $what"; pass=$((pass + 1)); else echo "  FAIL $what"; fail=$((fail + 1)); fi; }
release() {   # release <version> <dir with the tree> -> $T/rel-<version>
    local r=$T/rel-$1; mkdir -p "$r"
    ( cd "$2/.." && tar -czf "$r/source.tar.gz" "$(basename "$2")" )
    echo "$1 $(printf c%.0s {1..40})" > "$r/VERSION"
}
S=$T/src/dgx-spark; mkdir -p "$S/maintenance" "$S/docs"
echo "v1 script" > "$S/maintenance/a.sh"; echo "goes away" > "$S/docs/old.md"; echo "same" > "$S/README.md"
release fvllmp-2026.11.01-aaa "$S"
rm "$S/docs/old.md"; echo "v2 script" > "$S/maintenance/a.sh"; echo "new" > "$S/docs/new.md"
release fvllmp-2026.11.21-bbb "$S"
R=$T/home/dgx-spark

echo "installer: a release's source, installed and upgraded (no git)"
check "install" "$REPO/installer/release_source.sh" install "$T/rel-fvllmp-2026.11.01-aaa" "$R"
check "  ... its files and their hashes recorded" grep -q " maintenance/a.sh$" "$R/.fvllmp-files"
check "  ... the version" grep -q fvllmp-2026.11.01-aaa "$R/.fvllmp-release"
check "an install over an existing one: refused" bash -c "! '$REPO/installer/release_source.sh' install '$T/rel-fvllmp-2026.11.01-aaa' '$R'"
echo "local" > "$R/.env"; mkdir -p "$R/vllm_proxy_otp/federation/tls"; echo key > "$R/vllm_proxy_otp/federation/tls/node.key"
echo "changed by hand" > "$R/README.md"
out=$("$REPO/installer/release_source.sh" upgrade "$T/rel-fvllmp-2026.11.21-bbb" "$R" 2>&1)
check "upgrade" grep -q "fvllmp-2026.11.01-aaa -> fvllmp-2026.11.21-bbb" <<<"$out"
check "  ... a file the release dropped: removed" test ! -e "$R/docs/old.md"
check "  ... a changed file: the new one" grep -q "v2 script" "$R/maintenance/a.sh"
check "  ... a new file: there" test -f "$R/docs/new.md"
check "  ... the node's own files untouched (.env, its key)" bash -c "grep -q local '$R/.env' && grep -q key '$R/vllm_proxy_otp/federation/tls/node.key'"
check "  ... a release file changed by hand: kept beside, and named" bash -c "grep -q 'changed by hand' '$R/README.md.local-fvllmp-2026.11.01-aaa' && grep -q 'kept your change: README.md' <<<'$out'"
check "  ... and replaced by the release's" grep -q "^same$" "$R/README.md"
check "  ... where it came from" grep -q fvllmp-2026.11.01-aaa "$R/.fvllmp-release.previous"
check "  ... the new list" bash -c "grep -q ' docs/new.md$' '$R/.fvllmp-files' && ! grep -q ' docs/old.md$' '$R/.fvllmp-files'"

echo "installer: a git checkout, upgraded from the release's bundle"
G=$T/git/dgx-spark; mkdir -p "$G"; ( cd "$G" && git init -q && git config user.email t@t && git config user.name t \
  && echo one > f && git add f && git commit -qm one && echo two > f && git commit -qam two )
c2=$(git -C "$G" rev-parse HEAD); git -C "$G" bundle create -q "$T/b.bundle" HEAD
git -C "$G" checkout -q HEAD~1
RG=$T/rel-git; mkdir -p "$RG"; cp "$T/b.bundle" "$RG/source.bundle"; echo "fvllmp-2026.11.21-ggg $c2" > "$RG/VERSION"
echo "x" > "$G/f.extra"
check "upgrade: the checkout at the release's commit" bash -c "'$REPO/installer/release_source.sh' upgrade '$RG' '$G' && [[ \$(git -C '$G' rev-parse HEAD) == $c2 ]]"
git -C "$G" checkout -q HEAD~1; echo dirty >> "$G/f"
check "tracked files changed by hand: refused, nothing moved" bash -c "! '$REPO/installer/release_source.sh' upgrade '$RG' '$G' && grep -q dirty '$G/f'"

echo "installer: .env after an upgrade"
printf 'FEDERATION_NAME=lab-1\nUI_GATE_PASSWORD=secret\n' > "$T/env"
printf 'FEDERATION_NAME=@NODE@\nFVLLMP_HOST=@HOST@\nNEW_SETTING=on\nUI_GATE_PASSWORD=changeme\n' > "$T/tpl"
added=$("$REPO/installer/env_merge.sh" "$T/tpl" "$T/env" lab-1 10.0.0.9)
check "new keys added, filled in" bash -c "grep -q '^NEW_SETTING=on$' '$T/env' && grep -q '^FVLLMP_HOST=10.0.0.9$' '$T/env'"
check "every value it had kept" bash -c "grep -q '^UI_GATE_PASSWORD=secret$' '$T/env' && [[ \$(grep -c '^UI_GATE_PASSWORD=' '$T/env') == 1 ]]"
check "  ... and it says what it added" bash -c "[[ '$(echo $added)' == 'FVLLMP_HOST NEW_SETTING' ]]"

echo; echo "installer: $pass passed, $fail failed"; [[ $fail -eq 0 ]]
