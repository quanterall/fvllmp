#!/usr/bin/env bash
# Two simulated DGX on one host (docs/FEDERATION.md): this branch's
# vllm-proxy plus a fake vLLM each, on an internal Docker network with no
# published ports, so nothing running is touched. Checks overflow, the
# shared-slot cap, local priority and the token (driver.py). Removes every
# container, the network and its temp files when it ends.
#
#   docker build -t vllm-proxy-otp:fedtest vllm_proxy_otp   # not via compose:
#                                        # that would retag the live image
#   tests/federation_sim/run.sh
#
# IMAGE: the vllm-proxy image (vllm-proxy-otp:fedtest).
# PY_IMAGE: any image with python3 (python:3.11-slim; mem0-backend:latest works).
# HOLD=1: start everything, skip the scenarios, leave it running (debugging).
# FEDTEST_NET: the /24 prefix of the test network (172.31.254). Its own
#   subnet and fixed addresses, because on this host a firewall rule drops
#   traffic to the first address of a network Docker numbers itself
#   (172.23.0.2 on 11 Sep 2026; another service's netfilter was crash-looping).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
IMAGE=${IMAGE:-vllm-proxy-otp:fedtest}
PY_IMAGE=${PY_IMAGE:-python:3.11-slim}
NET=fedtest-net
PREFIX=${FEDTEST_NET:-172.31.254}
NAMES=(fedtest-stub-a fedtest-stub-b fedtest-proxy-a fedtest-proxy-b)
WORK=$(mktemp -d)

cleanup() {
    status=$?
    if [[ $status -ne 0 ]]; then
        echo "--- test containers"
        docker ps -a --filter name=fedtest- --format '{{.Names}}  {{.Status}}' || true
        for side in a b; do
            echo "--- fedtest-stub-$side log (last 15 lines)"
            docker logs --tail 15 "fedtest-stub-$side" 2>&1 || true
            echo "--- fedtest-proxy-$side log (last 12 lines)"
            docker logs --tail 12 "fedtest-proxy-$side" 2>&1 | cut -c1-220 || true
        done
    fi
    docker rm -f "${NAMES[@]}" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    exit $status
}
trap cleanup EXIT

docker network create --internal --subnet "$PREFIX.0/24" "$NET" >/dev/null
TOKEN_A=$(openssl rand -hex 32)
TOKEN_B=$(openssl rand -hex 32)

python3 "$HERE/make_config.py" "$ROOT/vllm_proxy_otp/config/sys.config" "$WORK"
mkdir -p "$WORK/peers-a" "$WORK/peers-b"
printf '{peer, #{name => <<"dgx-b">>, url => <<"http://proxy-b:8002">>, token => <<"%s">>}}.\n' "$TOKEN_B" \
    > "$WORK/peers-a/peers.config"
printf '{peer, #{name => <<"dgx-a">>, url => <<"http://proxy-a:8002">>, token => <<"%s">>}}.\n' "$TOKEN_A" \
    > "$WORK/peers-b/peers.config"
chmod -R a+rX "$WORK"   # read by the proxies' own user

declare -A IP=([stub-a]=11 [stub-b]=12 [proxy-a]=13 [proxy-b]=14)
for side in a b; do
    docker run -d --name "fedtest-stub-$side" --network "$NET" --network-alias "stub-$side" \
        --ip "$PREFIX.${IP[stub-$side]}" \
        -e "STUB_NAME=stub-$side" -e STUB_DELAY=5 \
        -v "$HERE/stub_vllm.py:/stub.py:ro" --entrypoint python "$PY_IMAGE" /stub.py >/dev/null
done
docker run -d --name fedtest-proxy-a --network "$NET" --network-alias proxy-a --ip "$PREFIX.${IP[proxy-a]}" \
    -e "FEDERATION_TOKEN=$TOKEN_A" \
    -v "$WORK/sys-a.config:/app/releases/1.0.0/sys.config:ro" \
    -v "$WORK/peers-a:/app/federation:ro" "$IMAGE" >/dev/null
docker run -d --name fedtest-proxy-b --network "$NET" --network-alias proxy-b --ip "$PREFIX.${IP[proxy-b]}" \
    -e "FEDERATION_TOKEN=$TOKEN_B" \
    -v "$WORK/sys-b.config:/app/releases/1.0.0/sys.config:ro" \
    -v "$WORK/peers-b:/app/federation:ro" "$IMAGE" >/dev/null

if [[ "${HOLD:-0}" == 1 ]]; then
    # Debugging: leave everything running; remove it by hand afterwards.
    trap - EXIT
    echo "held: docker rm -f ${NAMES[*]}; docker network rm $NET; rm -rf $WORK"
    exit 0
fi

docker run --rm --network "$NET" --ip "$PREFIX.20" -v "$HERE/driver.py:/driver.py:ro" \
    --entrypoint python "$PY_IMAGE" -u /driver.py
