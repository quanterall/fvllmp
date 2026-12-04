#!/usr/bin/env bash
# Four simulated DGX on one host (a relay chain: tests/federation_sim/driver_search.py)
# A - B - C - D, hop limit 3: A reaches D through B and C.
#
# Three simulated DGX on one host (run3.sh, which this is built from), set up the way owners set up real ones
# (docs/FEDERATION.md): each has a fake vLLM, this branch's vllm-proxy and a
# gate (nginx) with the real federation-tls.conf.off; maintenance/federation.sh
# makes their certificates, member tokens, pinned peers and charter
# acceptances, in a sandbox per DGX. Paired as a chain, A - B - C (A and C
# are not paired). Internal Docker network, no published ports, nothing
# running is touched; everything is removed at the end.
#
#   docker build -t vllm-proxy-otp:fedtest vllm_proxy_otp   # never via compose:
#                                        # that would retag the live image
#   tests/federation_sim/run3.sh
#
# Checks (driver3.py): TLS links with pinned certificates, the charter rule,
# capacity reachable over two hops with split horizon, overflow A -> B, the
# gate's refusals, alerts between DGXs (C silent: B raises peer_down;
# C, back, receives what was queued for it), and relay cards and routes
# (A sees C through B; B's owner withdraws: the route goes).
#
# IMAGE: the vllm-proxy image (vllm-proxy-otp:fedtest).
# PY_IMAGE: any image with python3 (mem0-backend:latest by default).
# HOLD=1: set up and start everything, leave it running (debugging).
# FEDBENCH_NET: the /24 prefix of the test network (10.231.77; 172.31.25x are taken here).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
IMAGE=${IMAGE:-vllm-proxy-otp:fedtest}
PY_IMAGE=${PY_IMAGE:-mem0-backend:latest}
NET=fedbench-net
PREFIX=${FEDBENCH_NET:-10.231.77}
NODES=(a b c d)
NAMES=()
for n in "${NODES[@]}"; do NAMES+=("fedbench-stub-$n" "fedbench-proxy-$n" "fedbench-gate-$n"); done
WORK=$(mktemp -d)

cleanup() {
    status=$?
    if [[ $status -ne 0 ]]; then
        echo "--- bench containers"
        docker ps -a --filter name=fedbench- --format '{{.Names}}  {{.Status}}' || true
        for n in "${NODES[@]}"; do
            echo "--- fedbench-proxy-$n log (last 12 lines)"
            docker logs --tail 12 "fedbench-proxy-$n" 2>&1 | cut -c1-220 || true
            echo "--- fedbench-gate-$n log (last 5 lines)"
            docker logs --tail 5 "fedbench-gate-$n" 2>&1 | cut -c1-220 || true
        done
    fi
    docker rm -f "${NAMES[@]}" fedbench-driver >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    exit $status
}
trap cleanup EXIT

# ── Each DGX's sandbox: the real scripts and files, set up as an owner would ──
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/docker"      # no live gate or proxy is reloaded
chmod +x "$WORK/bin/docker"
python3 "$HERE/make_config3.py" "$ROOT/vllm_proxy_otp/config/sys.config" "$WORK"
# D, as C: its own stub; and every DGX allows routes through two relays.
mkdir -p "$WORK/d/vllm_proxy_otp/federation"
sed 's/stub-c/stub-d/g' "$WORK/c/sys.config" > "$WORK/d/sys.config"
cp "$WORK/c/vllm_proxy_otp/federation/local.config" "$WORK/d/vllm_proxy_otp/federation/local.config"
# The hop limit 2: A's adverts reach C (through B), not D. D is found by a
# route search (vllm_route_search), up to 6 hops.
for n in a b c d; do printf '{federation_relay_hops, 2}.  %%%% bench\n{messages_tick_ms, 3000}.  %%%% bench\n' >> "$WORK/$n/vllm_proxy_otp/federation/local.config"; done
for n in "${NODES[@]}"; do
    d=$WORK/$n
    mkdir -p "$d/maintenance" "$d/ui_gate/servers" "$d/vllm_proxy_otp/federation/tls" "$d/docs"
    cp "$ROOT"/maintenance/{federation.sh,owner.sh,charter_chain.py} "$d/maintenance/"
    cp "$ROOT/ui_gate/servers/federation-tls.conf.off" "$d/ui_gate/servers/"
    cp -r "$ROOT/docs/charter" "$d/docs/"
    printf 'FEDERATION_NAME=dgx-%s\n' "$n" > "$d/.env"
done
fs() { local n=$1; shift; ( cd "$WORK/$n" && PATH="$WORK/bin:$PATH" PAGER=cat maintenance/federation.sh "$@" ); }

for n in "${NODES[@]}"; do fs "$n" tls init >/dev/null 2>&1; done

# Pairs: x issues y a member token, trusts y's certificate, and sets y as a
# peer over TLS with the token y issued to x.
declare -A TOK   # TOK[x>y] = the token y issued to x (x uses it when calling y)
pair() {
    local x=$1 y=$2
    local yx="$y>$x" xy="$x>$y"
    TOK[$yx]=$(fs "$x" member add "dgx-$y" 2>/dev/null)
    TOK[$xy]=$(fs "$y" member add "dgx-$x" 2>/dev/null)
    fs "$x" tls trust "dgx-$y" "$WORK/$y/vllm_proxy_otp/federation/tls/node.crt" >/dev/null 2>&1
    fs "$y" tls trust "dgx-$x" "$WORK/$x/vllm_proxy_otp/federation/tls/node.crt" >/dev/null 2>&1
    fs "$x" peer "dgx-$y" "https://gate-$y:8402" "${TOK[$xy]}" 2>/dev/null
    fs "$y" peer "dgx-$x" "https://gate-$x:8402" "${TOK[$yx]}" 2>/dev/null
}
pair a b
pair b c
pair c d

# The charter: each owner accepts version 1 (a terminal is required: script
# gives it one) and switches the rule on.
# Each version of the chain in turn, oldest first (tests/charter_accept_chain.sh).
for n in "${NODES[@]}"; do
    PATH="$WORK/bin:$PATH" PAGER=cat "$ROOT/tests/charter_accept_chain.sh" "$WORK/$n" "Bench owner $n"
    fs "$n" charter require on 2>/dev/null
done

# Relay (docs/RELAY-DESIGN.md): each owner makes an owner key, and signs a
# consent with it: A sends the coder model through relays, B and C relay, D serves.
M=Qwen3-Coder-Next
declare -A CONSENT=([a]="--send $M,fed-messages" [b]="--relay" [c]="--relay" [d]="--serve $M,fed-messages")
for n in "${NODES[@]}"; do
    ( cd "$WORK/$n" && printf 'pw-%s-12\npw-%s-12\npw-%s-12\npw-%s-12\n' $n $n $n $n | \
        script -qec "OWNER_KEY=$WORK/$n/owner.key maintenance/owner.sh init 'Bench owner $n'" /dev/null ) >/dev/null
    ( cd "$WORK/$n" && printf 'yes\npw-%s-12\n' $n | PATH="$WORK/bin:$PATH" \
        script -qec "OWNER_KEY=$WORK/$n/owner.key maintenance/federation.sh relay consent ${CONSENT[$n]}" /dev/null ) >/dev/null
    [[ -f $WORK/$n/vllm_proxy_otp/federation/relay/consent.json ]] || { echo "relay consent on $n failed"; exit 1; }
done

# Each owner pins its partners' owner keys (owner.sh pin, as join.sh does):
# their charter acceptances' owner signatures are checked against them.
pin_owner() {   # pin_owner <who> <partner>
    local who=$1 p=$2 fp
    fp=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["owner_sha256"][:20])' "$WORK/$p/vllm_proxy_otp/federation/owner/owner.json")
    ( cd "$WORK/$who" && printf '%s\npw-%s-12\n' "$fp" "$who" | PATH="$WORK/bin:$PATH" \
        script -qec "OWNER_KEY=$WORK/$who/owner.key maintenance/owner.sh pin dgx-$p $WORK/$p/vllm_proxy_otp/federation/owner/owner.json" /dev/null ) >/dev/null
    [[ -f $WORK/$who/vllm_proxy_otp/federation/tls/peers/dgx-$p.owner.json ]] || { echo "pinning $p's owner on $who failed"; exit 1; }
}
pin_owner a b; pin_owner b a; pin_owner b c; pin_owner c b; pin_owner c d; pin_owner d c
# No owner takes part without signing the charter with their owner key
# (always required since 2026-11-21): each owner signs what they accepted.
sign_charter() {   # sign_charter <who>
    local who=$1 f
    for f in "$WORK"/$who/vllm_proxy_otp/federation/charter/accepted/*.json; do
        ( cd "$WORK/$who" && printf 'pw-%s-12\n' "$who" | PATH="$WORK/bin:$PATH" \
            script -qec "OWNER_KEY=$WORK/$who/owner.key maintenance/federation.sh charter owner-sign $(basename "$f" .json)" /dev/null ) >/dev/null
    done
}
for n in a b c d; do sign_charter $n; done
printf '{federation_relay_share, #{<<"%s">> => 1}}.  %%%% relay share\n' "$M" >> "$WORK/d/vllm_proxy_otp/federation/local.config"

# The gates: the federation maps of the real nginx.conf and the real
# federation-tls.conf, proxying to this DGX's proxy container.
for n in "${NODES[@]}"; do
    d=$WORK/$n
    sed -i "s#proxy_pass http://127.0.0.1:18002;#proxy_pass http://proxy-$n:8002;#" "$d/ui_gate/servers/federation-tls.conf"
    {
        echo 'events {}'
        echo 'http {'
        echo '    map_hash_bucket_size 128;'
        sed -n '/# The federation over TLS (servers/,/^    }$/p' "$ROOT/ui_gate/nginx.conf"
        sed -n '/map \$http_x_proxy_auth \$fvllmp_fed_token_member/,/^    }$/p;/map "\$fvllmp_fed_cert_member/,/^    }$/p' "$ROOT/ui_gate/nginx.conf"
        echo '    include /etc/nginx/gate/servers/federation-tls.conf;'
        echo '}'
    } > "$d/gate.conf"
done

# For the driver: who issued which token, and where each DGX's files are.
echo '{}' > "$WORK/bench.json"
chmod -R a+rX "$WORK"   # read by the proxies' and gates' own users

# ── Containers ──────────────────────────────────────────────────────────────
docker network create --internal --subnet "$PREFIX.0/24" "$NET" >/dev/null
declare -A IP=([a]=10 [b]=20 [c]=30 [d]=40)
for n in "${NODES[@]}"; do
    base=${IP[$n]}
    docker run -d --name "fedbench-stub-$n" --network "$NET" --network-alias "stub-$n" --ip "$PREFIX.$((base + 1))" \
        -e "STUB_NAME=stub-$n" -e STUB_DELAY=3 \
        -v "$HERE/stub_vllm.py:/stub.py:ro" --entrypoint python3 "$PY_IMAGE" /stub.py >/dev/null
    docker run -d --name "fedbench-proxy-$n" --network "$NET" --network-alias "proxy-$n" --ip "$PREFIX.$((base + 2))" \
        -e "FEDERATION_NAME=dgx-$n" -e "FEDERATION_TOKEN=$(openssl rand -hex 32)" \
        -e VLLM_PROXY_CONFIG_FILE=/app/releases/1.0.0/sys.config \
        -v "$WORK/$n/sys.config:/app/releases/1.0.0/sys.config:ro" \
        -v "$WORK/$n/vllm_proxy_otp/federation:/app/federation:ro" "$IMAGE" >/dev/null
    docker run -d --name "fedbench-gate-$n" --network "$NET" --network-alias "gate-$n" --ip "$PREFIX.$((base + 3))" \
        -v "$WORK/$n/gate.conf:/etc/nginx/bench.conf:ro" \
        -v "$WORK/$n/ui_gate:/etc/nginx/gate:ro" \
        -v "$WORK/$n/vllm_proxy_otp/federation/tls:/etc/nginx/fedtls:ro" \
        nginx:1.27-alpine nginx -c /etc/nginx/bench.conf -g 'daemon off;' >/dev/null
done

if [[ "${HOLD:-0}" == 1 ]]; then
    trap - EXIT
    echo "held in $WORK: docker rm -f ${NAMES[*]}; docker network rm $NET; rm -rf $WORK"
    exit 0
fi

driver() {
    docker run --rm --name fedbench-driver --network "$NET" --ip "$PREFIX.99" \
        -v "$HERE/driver_search.py:/driver_search.py:ro" -v "$WORK:/bench:ro" \
        --entrypoint python3 "$PY_IMAGE" -u /driver_search.py "$@"
}

for n in a b c d; do FVLLMP_OWNER_API_KEY=$WORK/$n/owner-api.key fs "$n" message key 2>/dev/null; done
driver search
echo "ALL PASSED"
