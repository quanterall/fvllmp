#!/usr/bin/env bash
# The owner of a test node accepts the whole charter chain, oldest version
# first, as `federation.sh charter accept` offers it: version 1, then 2, ...
# (docs/CHARTER-AMENDING.md). For the suites' scratch nodes.
#
#   tests/charter_accept_chain.sh <node dir> <owner's name>
set -uo pipefail
d=$1 name=$2
acc=vllm_proxy_otp/federation/charter
for _ in 1 2 3 4 5 6 7 8 9 10; do
    next=$(cd "$d" && python3 maintenance/charter_chain.py --next docs/charter "$acc")
    h=$(cd "$d" && python3 -c "import sys; sys.path.insert(0, 'maintenance'); import charter_chain as c; print(c.charter_hash(sys.argv[1]))" "$next")
    [[ -f $d/$acc/accepted/$h.json ]] && exit 0
    ( cd "$d" && printf '%s\n%s\n' "${h:0:8}" "$name" | script -qec "maintenance/federation.sh charter accept" /dev/null ) >/dev/null 2>&1
    [[ -f $d/$acc/accepted/$h.json ]] || { echo "charter_accept_chain: $next not accepted on $d" >&2; exit 1; }
done
echo "charter_accept_chain: more than 10 versions?" >&2; exit 1
