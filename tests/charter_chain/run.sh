#!/usr/bin/env bash
# The charter's chain and core (maintenance/charter_chain.py), through the
# owner's own command (federation.sh charter accept), on a node in a scratch
# directory: what a later version may and may not do.
#
#   tests/charter_chain/run.sh
#
# Nothing on this host is reloaded (FVLLMP_NO_RELOAD=1). The owner's typed
# answers go through script(1), which gives them a terminal.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export FVLLMP_NO_RELOAD=1 PAGER=cat
pass=0 fail=0
ok()  { echo "  ok   $*"; pass=$((pass + 1)); }
bad() { echo "  FAIL $*"; fail=$((fail + 1)); }

N=$T/node
mkdir -p "$N/maintenance" "$N/ui_gate/servers" "$N/vllm_proxy_otp/federation" "$N/docs"
cp "$REPO/maintenance/federation.sh" "$REPO/maintenance/charter_chain.py" "$REPO/maintenance/owner.sh" "$N/maintenance/"
cp -r "$REPO/docs/charter" "$N/docs/"
cp "$REPO/ui_gate/servers/federation-tls.conf.off" "$N/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-x\nFVLLMP_HOST=10.60.0.9\n' > "$N/.env"
( cd "$N" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1

hash_of() { python3 -c "import sys; sys.path.insert(0, '$REPO/maintenance'); import charter_chain as c; print(c.charter_hash(sys.argv[1]))" "$1"; }
# accept <dir>: the owner accepts that version (types the hash's first 8 and a name).
accept() {
    local h; h=$(hash_of "$1")
    ( cd "$N" && printf '%s\nOwner X\n' "${h:0:8}" | script -qec "maintenance/federation.sh charter accept $1" /dev/null )
}
accepted() { test -f "$N/vllm_proxy_otp/federation/charter/accepted/$(hash_of "$1").json"; }
# variant <name> <python editing c (charter.json) and md (CHARTER.md text)>
variant() {
    local d=$T/$1; mkdir -p "$d"; cp "$V1/CHARTER.md" "$V1/charter.json" "$d/"
    python3 - "$d" "$2" <<'PY'
import json, sys
d, edit = sys.argv[1], sys.argv[2]
c = json.load(open(d + "/charter.json", encoding="utf-8"))
md = open(d + "/CHARTER.md", encoding="utf-8").read()
exec(edit)
json.dump(c, open(d + "/charter.json", "w", encoding="utf-8"), ensure_ascii=False, indent=2)
open(d + "/CHARTER.md", "w", encoding="utf-8").write(md)
PY
    echo "$d"
}

# Version 1, kept byte for byte beside the current version (docs/charter/versions/1).
V1=$REPO/docs/charter/versions/1
H1=$(hash_of "$V1")
echo "charter chain: version 1 is $H1"

accept "$V1" >/dev/null 2>&1
accepted "$V1" && ok "a fresh node accepts version 1 (its root)" || bad "a fresh node accepts version 1"

prev="c['previous'] = '$H1'; c['version'] = 2; md += '\\n(version 2)\\n'"
TIGHT=$(variant tight "$prev; c['absolute_categories'].append('P2.terrorism')")
WEAK_GONE=$(variant gone "$prev; [p['refuse'].__setitem__(slice(None), [r for r in p['refuse'] if r['id'] != 'P3.trafficking']) for p in c['principles']]")
WEAK_NOTABS=$(variant notabs "$prev; c['absolute_categories'].remove('P5.sexual_minors')")
WEAK_P3=$(variant p3 "$prev; c['absolute_categories'].remove('P3.*'); [p.__setitem__('absolute', False) for p in c['principles'] if p['id'] == 'P3']")
NOPREV=$(variant otherroot "md += '\\n(another federation)\\n'")
UNKNOWN=$(variant unknown "c['previous'] = '0' * 64; c['version'] = 2")
SAME=$(variant same "$prev")

for v in "$WEAK_GONE:a core category removed (P3.trafficking)" \
         "$WEAK_NOTABS:a core category no longer absolute (P5.sexual_minors)" \
         "$WEAK_P3:a whole absolute principle loosened (P3.* and P3 absolute)" \
         "$NOPREV:a different root (another federation)" \
         "$UNKNOWN:a predecessor this node never accepted"; do
    d=${v%%:*} what=${v#*:}
    out=$(accept "$d" 2>&1)
    if accepted "$d"; then bad "refused: $what"; else
        grep -qi "cannot be accepted" <<<"$out" && ok "refused: $what" || bad "refused, with the reason: $what ($out)"
    fi
done

accept "$SAME" >/dev/null 2>&1
accepted "$SAME" && ok "accepted: version 2 with the core unchanged" || bad "accepted: version 2 with the core unchanged"
out=$(accept "$TIGHT" 2>&1)
accepted "$TIGHT" && grep -q "grows by P2.terrorism" <<<"$out" && ok "accepted: version 2 adding to the core (P2.terrorism)" \
    || bad "accepted: version 2 adding to the core ($out)"

# A version 3 that drops what version 2 (TIGHT) added: the core of ITS predecessor counts.
H2=$(hash_of "$TIGHT")
V3=$(variant v3 "c['previous'] = '$H2'; c['version'] = 3; md += '\\n(version 3)\\n'")
accept "$V3" >/dev/null 2>&1
accepted "$V3" && bad "refused: version 3 dropping what version 2 added to the core" \
    || ok "refused: version 3 dropping what version 2 added to the core"

# The federation's own chain, on a fresh node: charter accept with no
# directory offers the oldest version not yet accepted, then the next.
N2=$T/fresh
mkdir -p "$N2/maintenance" "$N2/ui_gate/servers" "$N2/vllm_proxy_otp/federation" "$N2/docs"
cp "$REPO/maintenance/federation.sh" "$REPO/maintenance/charter_chain.py" "$REPO/maintenance/owner.sh" "$N2/maintenance/"
cp -r "$REPO/docs/charter" "$N2/docs/"
cp "$REPO/ui_gate/servers/federation-tls.conf.off" "$N2/ui_gate/servers/"
printf 'FEDERATION_NAME=lab-y\nFVLLMP_HOST=10.60.0.10\n' > "$N2/.env"
( cd "$N2" && maintenance/federation.sh init && maintenance/federation.sh tls init ) >/dev/null 2>&1
nxt() { ( cd "$N2" && python3 maintenance/charter_chain.py --next docs/charter vllm_proxy_otp/federation/charter ); }
CUR=$REPO/docs/charter HC=$(hash_of "$REPO/docs/charter")
if [[ $HC == "$H1" ]]; then
    [[ $(nxt) == docs/charter ]] && ok "the current version is version 1: offered first" || bad "next: $(nxt)"
else
    [[ $(nxt) == docs/charter/versions/1 ]] && ok "a fresh node is offered version 1 first" || bad "a fresh node is offered version 1 first ($(nxt))"
    out=$("$REPO/tests/charter_accept_chain.sh" "$N2" "Owner Y" 2>&1)
    test -f "$N2/vllm_proxy_otp/federation/charter/accepted/$H1.json" && test -f "$N2/vllm_proxy_otp/federation/charter/accepted/$HC.json" \
        && ok "accepting in turn: version 1, then the current version" || bad "accepting in turn ($out)"
    [[ $(nxt) == docs/charter ]] && ok "then nothing older is offered" || bad "then: $(nxt)"
fi

echo
echo "charter chain: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
