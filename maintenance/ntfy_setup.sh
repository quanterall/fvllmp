#!/usr/bin/env bash
# Set up ntfy on this DGX, once: the self-hosted push for the alerts
# (docs/FEDERATION.md, "Alerts between DGXs"). Run by the owner, in a
# terminal (it asks for the password of the owner's ntfy login).
#
#   maintenance/ntfy_setup.sh address[,address...]
#
# address: what the phone connects to: this node's public address, or (a
# node without one) a VPN server's public IP and/or a name pointing at it,
# written into the certificate. On a VPN server, the owner forwards a port
# there to this node's VPN address, port 2443 (with MASQUERADE, so that the
# node answers over the VPN rather than its default route).
#
# Does, each step only if not done yet:
#   1. a self-signed certificate (EC P-256, 10 years) in ntfy/tls/;
#   2. starts the ntfy container;
#   3. the owner's login "owner" (admin; the password is asked);
#   4. "notify", a user that may only publish to the topic, and its token,
#      saved to .env as NTFY_TOKEN for maintenance/alert_notify.py;
#   5. prints what to enter in the ntfy phone app, and the certificate's
#      fingerprint to compare when the app asks to trust it.
set -euo pipefail
cd "$(dirname "$0")/.."

ADDRS=${1:?usage: ntfy_setup.sh address[,address...] (what the phone connects to)}
TOPIC=fvllmp-alerts
TLS=ntfy/tls

die() { echo "ntfy_setup: $*" >&2; exit 1; }
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
set_env() {
    touch .env; chmod 600 .env
    if grep -q "^$1=" .env; then sed -i "s#^$1=.*#$1=$2#" .env; else echo "$1=$2" >> .env; fi
}

first=${ADDRS%%,*}
base=$(get_env NTFY_BASE_URL || true)
[[ -n "$base" ]] || { base="https://$first:2443"; set_env NTFY_BASE_URL "$base"; }

# 1. Certificate
mkdir -p "$TLS"
if [[ ! -f "$TLS/ntfy.crt" ]]; then
    san=$(IFS=,; for a in $ADDRS; do
              if [[ $a =~ ^[0-9.]+$ ]]; then printf 'IP:%s,' "$a"; else printf 'DNS:%s,' "$a"; fi
          done)
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
        -subj "/CN=fvllmp-ntfy" -addext "subjectAltName=${san%,}" \
        -keyout "$TLS/ntfy.key" -out "$TLS/ntfy.crt" 2>/dev/null
    chmod 600 "$TLS/ntfy.key"
    echo "ntfy_setup: certificate made for $ADDRS" >&2
fi

# 2. The container
docker compose up -d ntfy >/dev/null
for _ in $(seq 1 30); do
    curl -sf -m 3 http://127.0.0.1:2586/v1/health | grep -q true && break
    sleep 2
done
curl -sf -m 3 http://127.0.0.1:2586/v1/health | grep -q true || die "ntfy did not come up: docker logs ntfy"

users=$(docker exec ntfy ntfy user list 2>&1 || true)

# 3. The owner's login
if ! grep -q "^user owner" <<<"$users"; then
    [[ -t 0 ]] || die "run it in a terminal: it asks for the owner's ntfy password"
    read -r -s -p "Password for your ntfy login 'owner' (for the phone app): " pw; echo
    read -r -s -p "Again: " pw2; echo
    [[ -n "$pw" && "$pw" == "$pw2" ]] || die "the passwords differ or are empty"
    docker exec -e NTFY_PASSWORD="$pw" ntfy ntfy user add --role=admin owner >/dev/null
    unset pw pw2
    echo "ntfy_setup: login 'owner' made" >&2
fi

# 4. The notifier's user: may only publish to the topic
if ! grep -q "^user notify" <<<"$users"; then
    docker exec -e NTFY_PASSWORD="$(openssl rand -hex 24)" ntfy ntfy user add notify >/dev/null
    docker exec ntfy ntfy access notify "$TOPIC" write-only >/dev/null
fi
if [[ -z "$(get_env NTFY_TOKEN || true)" ]]; then
    tok=$(docker exec ntfy ntfy token add notify 2>&1 | grep -o 'tk_[A-Za-z0-9]*' | head -1)
    [[ -n "$tok" ]] || die "no token for 'notify'"
    set_env NTFY_TOKEN "$tok"
    echo "ntfy_setup: token for the notifier saved in .env (NTFY_TOKEN)" >&2
fi

cat <<INFO

ntfy is up. In the ntfy app on your phone:
  1. Settings -> Manage users -> add: server $base, user "owner", your password
  2. Subscribe to topic "$TOPIC" on server $base (Use another server)
  3. When the app asks to trust the certificate, compare its SHA-256 with:
     $(openssl x509 -in "$TLS/ntfy.crt" -noout -fingerprint -sha256 | cut -d= -f2)
Through a VPN server: forward a public port there to this node's VPN
address, port 2443 (with MASQUERADE), if not done yet. Then test:
  curl -sk -u owner $base/v1/health
INFO
