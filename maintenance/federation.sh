#!/usr/bin/env bash
# DGX federation settings that are secret or per host (docs/FEDERATION.md).
#
#   maintenance/federation.sh init
#       FEDERATION_TOKEN in .env, the peers file, and the gate's token map
#   maintenance/federation.sh token
#       prints this DGX's federation token, to give to the other DGX
#   maintenance/federation.sh peer remove <name>
#       this DGX no longer sends work to <name> (recreate vllm-proxy)
#   maintenance/federation.sh peer <name> <url> <token>
#       sets the other DGX, with ITS token, e.g.
#       peer dgx-b http://10.0.0.2:8002 <the peer's token>
#   maintenance/federation.sh enable | disable
#       federation on or off on this DGX
#   maintenance/federation.sh place <model> <peer>
#       this DGX sends every request for <model> to <peer> (the model runs
#       there only); `place <model> local` serves it from sys.config again
#   maintenance/federation.sh place <model> <peer> --or-local
#       prefer the peer; while it is unavailable, serve the model here from
#       its sys.config endpoint (the same name, this DGX's own copy)
#   maintenance/federation.sh lend <model> <slots>
#       slots of <model> the other DGX may use here (0: none)
#   maintenance/federation.sh reserve <model> <slots>
#       emergency reserve: slots of <model> lent only when a peer sends an
#       urgent signal, for at most 15 minutes (0: none)
#   maintenance/federation.sh prefer-peer <path-prefix>... | none
#       requests from these working directories run on the peer whenever it lends a free slot
#   maintenance/federation.sh compute-only
#       no agent memory on this DGX (a DGX that only runs models)
#   maintenance/federation.sh member add <name>
#       a member (another owner's DGX) gets a token of its own for sending
#       work here; prints it once, to give to that owner, who sets it with
#       `peer <this DGX's name> <this DGX's url> <token>`. Only its SHA-256
#       is kept here (members.config); the gate lets it through on :8002.
#   maintenance/federation.sh member remove <name>
#       that member can no longer send work here; nobody else is affected
#   maintenance/federation.sh member list
#   maintenance/federation.sh shared-token off | on
#       stop (or again) accepting this DGX's single FEDERATION_TOKEN, which
#       every peer used before members: off once every peer has its own
#   maintenance/federation.sh tls init
#       this DGX's own self-signed certificate (once); prints the file to
#       give to other owners and its fingerprint, to read out to them
#   maintenance/federation.sh tls trust <name> <their-cert.pem>
#       trust that DGX's certificate, received from its owner: it may call
#       this DGX on :8402 (with its member token), and this DGX pins it when
#       calling there (set the peer with an https://...:8402 url)
#   maintenance/federation.sh tls untrust <name> | tls list
#       No certificate authority: each DGX trusts exactly the certificates
#       its owner accepted (docs/FEDERATION.md, "TLS between owners").
#   maintenance/federation.sh charter show [dir]
#       the federation charter (docs/charter/ unless dir), its version and hash
#   maintenance/federation.sh charter accept [dir] [--by "<owner name>"]
#       the OWNER reads the charter and accepts it: types the first 8
#       characters of its hash; signed with this DGX's TLS key (tls init
#       first). Partners verify the signature with the certificate they pinned.
#   maintenance/federation.sh charter list | verify | retire <hash>
#       accepted versions here and at each peer; check the local copies;
#       stop accepting an old version
#   maintenance/federation.sh charter owner-sign <hash>
#       the owner signs, with the owner key, an acceptance made before it
#   maintenance/federation.sh charter require-owner on | off
#       on: a partner's acceptance counts only if its owner signed it (with
#       the owner key pinned here); turn on once every partner has
#   maintenance/federation.sh charter mode off | shadow | enforce
#       check each new human instruction against the charter: shadow = judged
#       and logged beside the request, nothing blocked (docs/CHARTER-PLAN.md
#       C4); enforce = judged in front of it, a refusal answered as such (C5)
#   maintenance/federation.sh charter refusals [n] | override <check id>
#       the latest refusals here | the owner marks one as wrong (signed with
#       the owner key; never one in the charter's core)
#   maintenance/federation.sh charter review [count]
#       what the judges would have refused (local work with its text)
#   maintenance/federation.sh charter require on | off
#       on: no work to or from a DGX without a version both accepted
#       (docs/CHARTER-PLAN.md, section 4)
#   maintenance/federation.sh relay consent [--send m1,m2] [--relay] [--serve m1,m2]
#       the OWNER's consent to relay (docs/RELAY-DESIGN.md), signed with the
#       owner key: send = this DGX's overflow of these models may run on DGXs
#       it never paired with; relay = pass sealed requests between partners
#       and the DGXs they reach; serve = run those models for such DGXs.
#       Anything not named is not consented. Shadow for now (R1): published
#       in this DGX's relay card, nothing is relayed yet.
#   maintenance/federation.sh relay share <model> <slots>
#       slots of that model for relayed requests (none by default; one
#       always stays local); they run only if the consent names the model
#   maintenance/federation.sh relay block <dgx> | unblock <dgx>
#       never send to, through, or serve for that DGX (no passphrase: it
#       only takes away)
#   maintenance/federation.sh relay list --contact <text> --region <text> | unlist
#       be found by other owners (signed with the owner key; passed on by
#       partners; nothing is trusted or paired by it)
#   maintenance/federation.sh relay off | show
#       withdraw the consent (no passphrase: it only takes away) | show it,
#       the cards and the routes the partners offer here
#   maintenance/federation.sh message send <node> [--to owner|app:<name>] --subject <text> [--task <node>:<id>] [--reply <id>]
#       a message to that node's owner or application (the text on stdin);
#   maintenance/federation.sh message list [in|out] | show <id>
#       this node's messages (docs/MESSAGES-DESIGN.md)
#   maintenance/federation.sh message find <node> | --owner <owner key sha256>
#       a route to a node or an owner beyond the ones advertised here
#   maintenance/federation.sh callback-to <partner> on|off
#       this DGX is behind NAT: keep a channel open to that partner, which
#       hands it requests over it (the partner: peer <this> callback://<this> <token>)
#   maintenance/federation.sh show
#       this DGX's own settings
#
# Files (gitignored): vllm_proxy_otp/federation/peers.config and
# local.config (this DGX's settings over sys.config), mounted into
# vllm-proxy; ui_gate/federation-token-<member>.map, the gate's copy of each
# member's token, and vllm_proxy_otp/federation/tls/ (certificates), for the
# gate's :8402, the only way other DGXs get in. vllm-proxy reads peers.config
# and local.config when it starts: recreate it after any command but token
# and show.
set -euo pipefail
cd "$(dirname "$0")/.."

PEERS=vllm_proxy_otp/federation/peers.config
LOCAL=vllm_proxy_otp/federation/local.config
MAP=ui_gate/federation-token.map
MEMBERS=vllm_proxy_otp/federation/members.config
TLS=vllm_proxy_otp/federation/tls
GATE_TLS_CONF=ui_gate/servers/federation-tls.conf
CHARTER_SRC=docs/charter
CHARTER_DIR=vllm_proxy_otp/federation/charter

die() { echo "federation: $*" >&2; exit 1; }
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
set_env() {
    touch .env
    chmod 600 .env
    if grep -q "^$1=" .env; then sed -i "s#^$1=.*#$1=$2#" .env; else echo "$1=$2" >> .env; fi
}

# This DGX's token; creates one when .env has none (or the template value).
token() {
    local t
    t=$(get_env FEDERATION_TOKEN || true)
    if [[ ! "$t" =~ ^[0-9a-f]{64}$ ]]; then
        t=$(openssl rand -hex 32)
        set_env FEDERATION_TOKEN "$t"
    fi
    printf '%s' "$t"
}

write_map() {
    # Read only by nginx's master (root), so 600.
    ( umask 077; printf '"%s" 1;\n' "$(token)" > "$MAP.new" )
    mv "$MAP.new" "$MAP"
}

# FVLLMP_NO_RELOAD=1: write the files only (tests/join runs two nodes in
# scratch directories on a host whose real gate and proxy must not reload).
reload_gate() {
    [[ ${FVLLMP_NO_RELOAD:-0} == 1 ]] && return 0
    if docker ps --format '{{.Names}}' | grep -qx ui-gate; then
        docker exec ui-gate test -d /etc/nginx/fedtls \
            || die "ui-gate predates the federation TLS mount; recreate it: docker compose up -d --no-deps ui-gate"
        docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -t -q
        local before
        before=$(docker exec ui-gate sh -c 'pgrep -f "[n]ginx: worker" | sort | tr "\n" " "')
        docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -s reload
        #% `-s reload` returns before the old workers stop taking connections:
        #% a request a second later still passed under the old rules (an
        #% application just removed, 2026-11-16). Wait for the new workers and
        #% the old ones to be gone, so "removed" is true when it is printed.
        local i now
        for i in $(seq 1 50); do
            now=$(docker exec ui-gate sh -c 'pgrep -f "[n]ginx: worker" | sort | tr "\n" " "')
            [[ -n $now && $(comm -12 <(tr ' ' '\n' <<<"$before" | grep .) <(tr ' ' '\n' <<<"$now" | grep .) | wc -l) -eq 0 ]] && break
            sleep 0.2
        done
    fi
}

# vllm-proxy re-reads its members (and local.config) without a restart.
reload_proxy() {
    [[ ${FVLLMP_NO_RELOAD:-0} == 1 ]] && return 0
    if docker ps --format '{{.Names}}' | grep -qx vllm-proxy; then
        curl -sf -m 10 -X POST http://127.0.0.1:18002/admin/reload >/dev/null \
            || echo "federation: vllm-proxy did not take the reload; recreate it" >&2
    fi
}

name_ok() { [[ $1 =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "name: lowercase letters, digits, . _ -"; }

ensure_peers_file() {
    mkdir -p "$(dirname "$PEERS")"
    chmod 755 "$(dirname "$PEERS")"
    if [[ ! -f "$PEERS" ]]; then
        printf '%s\n' \
            '%% The other DGX systems, one per line (docs/FEDERATION.md):' \
            '%% {peer, #{name => <<"dgx-b">>, url => <<"http://10.0.0.2:8002">>, token => <<"THEIR token">>}}.' \
            > "$PEERS"
    fi
    chmod 644 "$PEERS"   # read by the vllmproxy user inside the container
}

# Replaces the line tagged "%% <tag>" in local.config with <line> (none: removes it).
set_local() {
    local tag=$1 line=${2:-}
    mkdir -p "$(dirname "$LOCAL")"
    chmod 755 "$(dirname "$LOCAL")"
    touch "$LOCAL"
    {
        awk -v t="  %% $tag" 'substr($0, length($0) - length(t) + 1) != t' "$LOCAL"
        [[ -z "$line" ]] || printf '%s  %%%% %s\n' "$line" "$tag"
    } > "$LOCAL.new"
    chmod 644 "$LOCAL.new"
    mv "$LOCAL.new" "$LOCAL"
}

fingerprint() {   # <cert> <sha1|sha256>: lowercase hex, no colons (nginx's $ssl_client_fingerprint is SHA-1)
    openssl x509 -in "$1" -noout -fingerprint "-$2" | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f'
}

# The gate's view of tls/peers/: the certificates it accepts on :8402 and
# whose each one is; the :8402 server only while there is one to accept.
# Relayed tasks (docs/RELAY-DESIGN.md §12): where vllm-proxy hands a task it
# opened to this node's task runner, through the gate on the stack network's
# host address, with a key only the proxy and the gate know. Only on a node
# with the task runner (its gate key exists) and the stack network up.
relay_tasks_gate() {
    local conf=ui_gate/servers/relay-tasks.conf key=vllm_proxy_otp/federation/relay-tasks.key gw
    gw=${FVLLMP_STACK_GW:-$(docker network inspect "${COMPOSE_PROJECT_NAME:-$(basename "$PWD")}_stack-net" \
                              -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)}
    if ! ls ui_gate/fed-tasks-key*.inc >/dev/null 2>&1 || [[ ! $gw =~ ^[0-9.]+$ ]]; then
        rm -f "$conf"; set_local "relay tasks"; return 0
    fi
    [[ -s $key ]] || ( umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$key" )
    chmod 644 "$key"   # vllm-proxy reads it as its own user (uid 100), as it reads tls/node.key
    sed -e "s/@GW@/$gw/" -e "s/@KEY@/$(cat "$key")/" ui_gate/servers/relay-tasks.conf.off > "$conf.new"
    chmod 600 "$conf.new"; mv "$conf.new" "$conf"
    set_local "relay tasks" "{federation_relay_tasks_url, \"http://$gw:18110\"}."
}

rebuild_tls() {
    local f n
    shopt -s nullglob
    local certs=("$TLS"/peers/*.crt)
    shopt -u nullglob
    cat "${certs[@]}" /dev/null > "$TLS/trusted.pem.new"
    for f in "${certs[@]}"; do
        n=$(basename "$f" .crt); n=${n%.next}   # <name>.next.crt: its key change, accepted
        printf '%s %s;\n' "$(fingerprint "$f" sha1)" "$n"
    done > "$TLS/cert-members.map.new"
    chmod 644 "$TLS/trusted.pem.new" "$TLS/cert-members.map.new"
    mv "$TLS/trusted.pem.new" "$TLS/trusted.pem"
    mv "$TLS/cert-members.map.new" "$TLS/cert-members.map"
    #% Application identities (2026-11-16, superseded the same day by node-to-
    #% node trust): their leftovers no longer open anything.
    rm -rf "$TLS/apps" "$TLS/cert-apps.map"
    rm -f ui_gate/fed-app-token-*.map
    if [[ -f "$TLS/node.crt" && ${#certs[@]} -gt 0 ]]; then
        cp ui_gate/servers/federation-tls.conf.off "$GATE_TLS_CONF"
    else
        rm -f "$GATE_TLS_CONF"
    fi
    relay_tasks_gate
    # The gate matches a member's token to its certificate by name: a
    # member's token map says its name (written as 1 before TLS).
    for f in ui_gate/federation-token-*.map; do
        [[ -f "$f" ]] || continue
        n=$(basename "$f" .map); n=${n#federation-token-}
        sed -i "s/\" [^;]*;\$/\" $n;/" "$f"
    done
}

# charter_hash <dir>: the charter's version identity (docs/CHARTER-PLAN.md,
# section 3): SHA-256 over a tag, SHA-256(CHARTER.md) and SHA-256 of
# charter.json canonical (sorted keys, no whitespace, UTF-8), so that
# reformatting the JSON does not change it.
charter_hash() {
    python3 - "$1" <<'PY'
import hashlib, json, sys
d = sys.argv[1]
md = open(d + "/CHARTER.md", "rb").read()
js = json.dumps(json.load(open(d + "/charter.json", encoding="utf-8")),
                sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
print(hashlib.sha256(b"dgx-federation-charter\n" + hashlib.sha256(md).digest()
                     + hashlib.sha256(js).digest()).hexdigest())
PY
}
charter_version() {
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1] + "/charter.json")).get("version", "?"))' "$1"
}

model_ok() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]] || die "model name: letters, digits, . _ : / -"; }

case "${1:-}" in
    init)
        token >/dev/null
        ensure_peers_file
        write_map
        reload_gate
        echo "federation: token in .env, peers in $PEERS, gate map in $MAP" >&2
        ;;
    token)
        token
        echo
        ;;
    peer)
        if [[ ${2:-} == remove ]]; then
            [[ $# -eq 3 ]] || die "usage: peer remove <name>"
            name_ok "$3"
            ensure_peers_file
            { grep -v "name => <<\"$3\">>" "$PEERS" || true; } > "$PEERS.new"
            chmod 644 "$PEERS.new"
            mv "$PEERS.new" "$PEERS"
            echo "federation: peer $3 removed; recreate vllm-proxy to drop it" >&2
            exit 0
        fi
        [[ $# -eq 4 ]] || die "usage: peer <name> <url> <token>"
        [[ $2 =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "name: lowercase letters, digits, . _ -"
        [[ $3 =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ || $3 == "callback://$2" ]] \
            || die "url like https://10.0.0.2:8402 (or callback://$2: a DGX behind NAT, over the channel it opens)"
        [[ $4 =~ ^[0-9a-f]{64}$ ]] || die "token: 64 hex characters (the other DGX's 'federation.sh token')"
        ensure_peers_file
        {
            grep -v "name => <<\"$2\">>" "$PEERS" || true
            if [[ ( $3 == https://* || $3 == callback://* ) && -f "$TLS/peers/$2.crt" ]]; then
                printf '{peer, #{name => <<"%s">>, url => <<"%s">>, token => <<"%s">>, cert => <<"tls/peers/%s.crt">>}}.\n' "$2" "$3" "$4" "$2"
            else
                printf '{peer, #{name => <<"%s">>, url => <<"%s">>, token => <<"%s">>}}.\n' "$2" "$3" "$4"
            fi
        } > "$PEERS.new"
        chmod 644 "$PEERS.new"
        mv "$PEERS.new" "$PEERS"
        if [[ $3 == http://* ]]; then
            echo "federation: warning: the gates accept other DGXs only on :8402 over TLS (tls init / tls trust, then https://<host>:8402)" >&2
        fi
        if [[ $3 == https://* && ! -f "$TLS/peers/$2.crt" ]]; then
            echo "federation: warning: no certificate for $2 (tls trust $2 <file>): https without a pin checks a public CA instead" >&2
        fi
        echo "federation: peer $2 -> $3 set; recreate vllm-proxy to load it" >&2
        ;;
    enable|disable)
        [[ $1 == enable ]] && v=true || v=false
        set_local "enabled" "{federation_enabled, $v}."
        echo "federation: ${1}d on this DGX; recreate vllm-proxy" >&2
        ;;
    place)
        [[ $# -eq 3 || ( $# -eq 4 && $4 == --or-local ) ]] || die "usage: place <model> <peer|local> [--or-local]"
        model_ok "$2"
        if [[ $3 == local ]]; then
            set_local "place $2"
            echo "federation: $2 served here again; recreate vllm-proxy" >&2
        else
            [[ $3 =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "peer: a name set with 'peer'"
            grep -q "name => <<\"$3\">>" "$PEERS" 2>/dev/null \
                || echo "federation: warning: no peer $3 yet (set it with 'peer')" >&2
            if [[ ${4:-} == --or-local ]]; then
                #% Prefer the peer, run here when it is unavailable: keep this
                #% DGX's own endpoint for the model (from sys.config) beside it.
                ep=$(erl -noshell -eval '{ok,[C]}=file:consult("vllm_proxy_otp/config/sys.config"), {vllm_proxy,E}=lists:keyfind(vllm_proxy,1,C), R=proplists:get_value(model_registry,E,#{}), case maps:find(list_to_binary(hd(init:get_plain_arguments())),R) of {ok,#{endpoint:=P}} -> io:format("~s",[P]); _ -> ok end, halt().' -extra "$2")
                [[ -n "$ep" ]] || die "$2 has no local endpoint in sys.config's model_registry: --or-local needs one"
                set_local "place $2" \
                    "{model_registry, #{<<\"$2\">> => #{peer => <<\"$3\">>, endpoint => <<\"$ep\">>}}}."
            else
                set_local "place $2" \
                    "{model_registry, #{<<\"$2\">> => #{peer => <<\"$3\">>}}}."
            fi
            echo "federation: $2 now runs on $3; recreate vllm-proxy" >&2
        fi
        ;;
    lend)
        [[ $# -eq 3 && $3 =~ ^[0-9]+$ ]] || die "usage: lend <model> <slots>"
        model_ok "$2"
        set_local "lend $2" "{federation_share, #{<<\"$2\">> => $3}}."
        echo "federation: $2 lends $3 slot(s); recreate vllm-proxy" >&2
        ;;
    reserve)
        [[ $# -eq 3 && $3 =~ ^[0-9]+$ ]] || die "usage: reserve <model> <slots>"
        model_ok "$2"
        if [[ $3 == 0 ]]; then
            set_local "reserve $2"
        else
            set_local "reserve $2" "{federation_burst_share, #{<<\"$2\">> => $3}}."
        fi
        reload_proxy
        echo "federation: emergency reserve of $2: $3 slot(s)" >&2
        ;;
    prefer-peer)
        #% Requests whose working directory starts with one of these paths run
        #% on the peer whenever one lends a free slot, and here only when none
        #% does: e.g. one team (/home/alice/) on a peer.
        [[ $# -ge 2 ]] || die "usage: prefer-peer <path-prefix>... | prefer-peer none"
        shift
        if [[ $1 == none ]]; then
            set_local "prefer-peer"
            echo "federation: no project prefers the peer; reload vllm-proxy" >&2
        else
            keys=()
            for k in "$@"; do
                [[ $k =~ ^/[A-Za-z0-9._/-]+$ ]] || die "path prefix: an absolute path"
                keys+=("<<\"$k\">>")
            done
            set_local "prefer-peer" "{federation_prefer_peer, [$(IFS=,; echo "${keys[*]}")]}."
            echo "federation: ${#keys[@]} project(s) prefer the peer; reload vllm-proxy" >&2
        fi
        ;;
    compute-only)
        set_local "compute-only memory" "{memory_backend, disabled}."
        set_local "compute-only trajrag" "{trajrag_enabled, false}."
        echo "federation: no agent memory on this DGX; recreate vllm-proxy" >&2
        ;;
    member)
        case "${2:-}" in
            add)
                [[ $# -eq 3 ]] || die "usage: member add <name>"
                name_ok "$3"
                t=$(openssl rand -hex 32)
                hash=$(printf '%s' "$t" | sha256sum | cut -d' ' -f1)
                mkdir -p "$(dirname "$MEMBERS")"
                touch "$MEMBERS"
                {
                    grep -v "name => <<\"$3\">>" "$MEMBERS" || true
                    printf '{member, #{name => <<"%s">>, token_sha256 => <<"%s">>}}.\n' "$3" "$hash"
                } > "$MEMBERS.new"
                chmod 644 "$MEMBERS.new"   # hashes only; read by vllmproxy in the container
                mv "$MEMBERS.new" "$MEMBERS"
                ( umask 077; printf '"%s" %s;\n' "$t" "$3" > "ui_gate/federation-token-$3.map" )
                reload_gate
                reload_proxy
                echo "federation: member $3 added. Give its owner this token, once. This DGX keeps its hash, and the gate a copy (mode 600):" >&2
                printf '%s\n' "$t"
                ;;
            remove)
                [[ $# -eq 3 ]] || die "usage: member remove <name>"
                name_ok "$3"
                [[ -f "$MEMBERS" ]] && { grep -v "name => <<\"$3\">>" "$MEMBERS" > "$MEMBERS.new" || true; chmod 644 "$MEMBERS.new"; mv "$MEMBERS.new" "$MEMBERS"; }
                rm -f "ui_gate/federation-token-$3.map"
                reload_gate
                reload_proxy
                echo "federation: member $3 removed; its token no longer works here" >&2
                ;;
            list)
                sed -n 's/^{member, #{name => <<"\([^"]*\)">>.*/\1/p' "$MEMBERS" 2>/dev/null
                ;;
            *) die "usage: member add|remove <name> | member list" ;;
        esac
        ;;
    shared-token)
        case "${2:-}" in
            off)
                set_local "shared token" "{federation_accept_shared_token, false}."
                rm -f "$MAP"
                reload_gate
                reload_proxy
                echo "federation: only members' own tokens are accepted now" >&2
                ;;
            on)
                set_local "shared token"
                write_map
                reload_gate
                reload_proxy
                echo "federation: this DGX's single token is accepted again by vllm-proxy (the gate passes peers only on :8402, with a member token)" >&2
                ;;
            *) die "usage: shared-token off|on" ;;
        esac
        ;;
    tls)
        case "${2:-}" in
            init)
                name=$(get_env FEDERATION_NAME || true)
                [[ -n "$name" ]] || die "set FEDERATION_NAME in .env first (this DGX's name, e.g. dgx-a)"
                mkdir -p "$TLS/peers"
                chmod 755 "$TLS" "$TLS/peers"
                if [[ ! -f "$TLS/node.crt" ]]; then
                    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
                        -days 3650 -subj "/CN=$name" \
                        -keyout "$TLS/node.key" -out "$TLS/node.crt" 2>/dev/null
                    # Read by vllmproxy and nginx inside the containers; the
                    # home directory (750) keeps the host's other users out.
                    chmod 644 "$TLS/node.crt" "$TLS/node.key"
                    echo "federation: made this DGX's certificate ($name, 10 years)" >&2
                fi
                rebuild_tls
                reload_gate
                echo "federation: give other owners $TLS/node.crt and read them its fingerprint:" >&2
                fingerprint "$TLS/node.crt" sha256
                ;;
            trust)
                [[ $# -eq 4 ]] || die "usage: tls trust <name> <their-cert.pem>"
                name_ok "$3"
                [[ -f "$TLS/node.crt" ]] || die "no certificate of this DGX yet: tls init"
                n=$(grep -c 'BEGIN CERTIFICATE' "$4" || true)
                [[ $n -eq 1 ]] || die "$4: expected exactly one certificate, found $n"
                openssl x509 -in "$4" -noout -checkend 0 >/dev/null || die "$4: expired or unreadable"
                cp "$4" "$TLS/peers/$3.crt.new"
                chmod 644 "$TLS/peers/$3.crt.new"
                mv "$TLS/peers/$3.crt.new" "$TLS/peers/$3.crt"
                rebuild_tls
                reload_gate
                echo "federation: $3 trusted. Check this fingerprint with its owner, by phone or in person:" >&2
                fingerprint "$TLS/peers/$3.crt" sha256
                grep -q "name => <<\"$3\">>" "$MEMBERS" 2>/dev/null \
                    || echo "federation: $3 is not a member yet: member add $3 (its token)" >&2
                ;;
            untrust)
                [[ $# -eq 3 ]] || die "usage: tls untrust <name>"
                name_ok "$3"
                rm -f "$TLS/peers/$3.crt" "$TLS/peers/$3.next.crt"
                rebuild_tls
                reload_gate
                echo "federation: $3's certificate is no longer accepted; a peer pinned to it is not used" >&2
                ;;
            rebuild)
                # the gate's view of tls/peers/ again (join.sh, after a key change)
                rebuild_tls
                reload_gate
                ;;
            list)
                [[ -f "$TLS/node.crt" ]] && echo "this DGX  $(fingerprint "$TLS/node.crt" sha256)"
                for f in "$TLS"/peers/*.crt; do
                    [[ -f "$f" ]] && echo "$(basename "$f" .crt)  $(fingerprint "$f" sha256)"
                done
                ;;
            *) die "usage: tls init | tls trust <name> <cert> | tls untrust <name> | tls rebuild | tls list" ;;
        esac
        ;;
    charter)
        case "${2:-}" in
            show)
                src=${3:-$CHARTER_SRC}
                [[ -f "$src/CHARTER.md" && -f "$src/charter.json" ]] || die "no charter in $src"
                cat "$src/CHARTER.md"
                echo
                echo "version $(charter_version "$src"), hash $(charter_hash "$src")"
                ;;
            accept)
                shift 2
                src=$CHARTER_SRC by=""
                while [[ $# -gt 0 ]]; do
                    case "$1" in
                        --by) by=${2:-}; shift 2 ;;
                        *) src=$1; shift ;;
                    esac
                done
                if [[ $src == "$CHARTER_SRC" ]]; then
                    # The oldest version of the chain not accepted here: a new
                    # node accepts version 1 first, then each later one.
                    src=$(python3 maintenance/charter_chain.py --next "$CHARTER_SRC" "$CHARTER_DIR")
                    [[ $src == "$CHARTER_SRC" ]] || [[ ${CHARTER_MESSAGE:-0} == 1 ]] \
                        || echo "federation: first version $(charter_version "$src") ($src); then run accept again for version $(charter_version "$CHARTER_SRC")" >&2
                fi
                [[ -f "$src/CHARTER.md" && -f "$src/charter.json" ]] || die "no charter in $src"
                [[ -f "$TLS/node.key" && -f "$TLS/node.crt" ]] || die "no certificate of this DGX yet: tls init"
                node=$(get_env FEDERATION_NAME || true)
                [[ -n "$node" ]] || die "set FEDERATION_NAME in .env first"
                h=$(charter_hash "$src")
                v=$(charter_version "$src")
                [[ -f "$CHARTER_DIR/accepted/$h.json" ]] && { echo "federation: version $v ($h) is already accepted here" >&2; exit 0; }
                # The chain and the core (maintenance/charter_chain.py): a later
                # version must follow one accepted here and keep every absolute
                # category; a different root is another federation.
                chain=$(python3 maintenance/charter_chain.py "$src" "$CHARTER_DIR") \
                    || die "charter version $v ($h) cannot be accepted here: $chain"
                echo "federation: $chain" >&2
                cert=$(fingerprint "$TLS/node.crt" sha256)
                if [[ ${CHARTER_MESSAGE:-0} == 1 ]]; then
                    # For the owner's dashboard: what the owner's signature covers.
                    [[ -n "$by" ]] || die "--by <the owner's name>"
                    printf 'fvllmp-charter-owner|%s|%s|%s|%s\n' "$h" "$node" "${FVLLMP_AT:?FVLLMP_AT}" "$by"
                    exit 0
                fi
                if [[ -n ${FVLLMP_OWNER_SIGNATURE:-} && -f vllm_proxy_otp/federation/owner/owner.json ]]; then
                    # From the owner's dashboard: the owner read it there, typed
                    # the hash's first 8 (FVLLMP_TYPED), and signed.
                    confirm=${FVLLMP_TYPED:-}
                    [[ -n "$by" ]] || die "not accepted: --by <the owner's name>"
                else
                    [[ -t 0 ]] || die "accept is the owner's own decision: run it in a terminal"
                    ${PAGER:-less} "$src/CHARTER.md" || cat "$src/CHARTER.md"
                    echo
                    echo "Charter version $v"
                    echo "hash $h"
                    echo "It applies to ALL work on this DGX ($node), local and federated."
                    read -r -p "To accept it, type the first 8 characters of the hash: " confirm
                    [[ -n "$by" ]] || read -r -p "Your name, as the owner accepting it: " by
                fi
                [[ "$confirm" == "${h:0:8}" ]] || die "not accepted"
                [[ -n "$by" ]] || die "not accepted: no name"
                at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
                sig=$(printf 'fvllmp-charter-accept|%s|%s|%s|%s|%s' "$h" "$node" "$at" "$cert" "$by" \
                      | openssl dgst -sha256 -sign "$TLS/node.key" | base64 -w0)
                # The owner's own signature (maintenance/owner.sh), when the
                # owner has a key: the node's key alone does not accept for them.
                osig=""
                if [[ -f vllm_proxy_otp/federation/owner/owner.json ]]; then
                    source maintenance/owner.sh
                    osig=$(owner_sign "$(printf 'fvllmp-charter-owner|%s|%s|%s|%s' "$h" "$node" "$at" "$by")") \
                        || die "not accepted: the owner key did not sign (passphrase?)"
                fi
                mkdir -p "$CHARTER_DIR/$h" "$CHARTER_DIR/accepted"
                chmod 755 "$CHARTER_DIR" "$CHARTER_DIR/$h" "$CHARTER_DIR/accepted"
                cp "$src/CHARTER.md" "$src/charter.json" "$CHARTER_DIR/$h/"
                chmod 444 "$CHARTER_DIR/$h/CHARTER.md" "$CHARTER_DIR/$h/charter.json"
                python3 - "$CHARTER_DIR/accepted/$h.json" "$h" "$v" "$node" "$cert" "$at" "$by" "$sig" "$osig" <<'PY'
import json, sys
out, h, v, node, cert, at, by, sig, osig = sys.argv[1:]
rec = {"charter_hash": h, "charter_version": int(v) if v.isdigit() else v, "node": node,
       "cert_sha256": cert, "accepted_at": at, "accepted_by": by, "signature": sig}
if osig:
    rec["owner_signature"] = osig
open(out, "w").write(json.dumps(rec, indent=2, ensure_ascii=False) + "\n")
PY
                chmod 644 "$CHARTER_DIR/accepted/$h.json"
                reload_proxy
                echo "federation: charter version $v accepted on $node by $by, signed ($h)" >&2
                ;;
            list)
                echo "# accepted here"
                for f in "$CHARTER_DIR"/accepted/*.json; do
                    [[ -f "$f" ]] || continue
                    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("  version %s  %s  by %s at %s" % (r["charter_version"], r["charter_hash"], r["accepted_by"], r["accepted_at"]))' "$f"
                done
                echo "# the proxy's view (required, and each peer: verified versions, common)"
                curl -sf -m 10 http://127.0.0.1:18002/federation | python3 -c '
import json, sys
d = json.load(sys.stdin); c = d.get("charter", {})
print("  required:", c.get("required"), " accepted (verified):", [r["charter_hash"][:12] for r in c.get("accepted", [])])
for p in d.get("peers", []):
    ch = p.get("charter", {})
    print("  peer %s: verified %s, signed by its owner %s, common %s, ok %s" % (p["name"], [h[:12] for h in ch.get("verified", [])],
          [h[:12] for h in ch.get("owner_signed", [])], [h[:12] for h in ch.get("common", [])], ch.get("ok")))' || echo "  (vllm-proxy did not answer)"
                ;;
            verify)
                rc=0
                for f in "$CHARTER_DIR"/accepted/*.json; do
                    [[ -f "$f" ]] || continue
                    h=$(basename "$f" .json)
                    if [[ "$(charter_hash "$CHARTER_DIR/$h")" != "$h" ]]; then
                        echo "  $h: the frozen copy no longer matches its hash"; rc=1; continue
                    fi
                    node=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["node"])' "$f")
                    at=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["accepted_at"])' "$f")
                    cert=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cert_sha256"])' "$f")
                    by=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["accepted_by"])' "$f")
                    sig=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["signature"])' "$f")
                    [[ "$cert" == "$(fingerprint "$TLS/node.crt" sha256)" ]] || { echo "  $h: signed by another certificate"; rc=1; continue; }
                    osig=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("owner_signature", ""))' "$f")
                    if printf 'fvllmp-charter-accept|%s|%s|%s|%s|%s' "$h" "$node" "$at" "$cert" "$by" \
                       | openssl dgst -sha256 -verify <(openssl x509 -in "$TLS/node.crt" -pubkey -noout) \
                                 -signature <(printf '%s' "$sig" | base64 -d) >/dev/null; then
                        if [[ -z $osig ]]; then
                            echo "  $h: ok (the node's signature; not yet the owner's: charter owner-sign $h)"
                        elif printf 'fvllmp-charter-owner|%s|%s|%s|%s' "$h" "$node" "$at" "$by" \
                             | openssl dgst -sha256 -verify <(python3 -c 'import json,sys; sys.stdout.write(json.load(open(sys.argv[1]))["owner_pub"])' vllm_proxy_otp/federation/owner/owner.json) \
                                       -signature <(printf '%s' "$osig" | base64 -d) >/dev/null 2>&1; then
                            echo "  $h: ok, signed by the node and by its owner"
                        else
                            echo "  $h: BAD owner signature"; rc=1
                        fi
                    else
                        echo "  $h: BAD signature"; rc=1
                    fi
                done
                exit $rc
                ;;
            owner-sign)
                # An acceptance made before the owner key: the owner signs it
                # now (the same version, name and time; nothing is accepted
                # anew). CHARTER_MESSAGE=1: what the owner's dashboard signs.
                [[ $# -eq 3 && $3 =~ ^[0-9a-f]{64}$ ]] || die "usage: charter owner-sign <hash>"
                f="$CHARTER_DIR/accepted/$3.json"
                [[ -f $f ]] || die "not accepted here: $3"
                [[ -f vllm_proxy_otp/federation/owner/owner.json ]] || die "no owner key: maintenance/owner.sh init (or the Owner tab) first"
                msg=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.stdout.write("fvllmp-charter-owner|%s|%s|%s|%s" % (r["charter_hash"], r["node"], r["accepted_at"], r["accepted_by"]))' "$f")
                if [[ ${CHARTER_MESSAGE:-0} == 1 ]]; then printf '%s\n' "$msg"; exit 0; fi
                source maintenance/owner.sh
                if [[ -z ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
                    [[ -t 0 ]] || die "signing is the owner's own act: run it in a terminal"
                    echo "Sign your acceptance of charter $3 ($(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("version %s, accepted by %s at %s" % (r.get("charter_version"), r["accepted_by"], r["accepted_at"]))' "$f")) with your owner key."
                fi
                osig=$(owner_sign "$msg") || die "not signed: nothing changed"
                python3 - "$f" "$osig" <<'PY'
import json, sys
f, osig = sys.argv[1:]
r = json.load(open(f)); r["owner_signature"] = osig
open(f + ".new", "w").write(json.dumps(r, indent=2, ensure_ascii=False) + "\n")
PY
                chmod 644 "$f.new"; mv "$f.new" "$f"
                reload_proxy
                echo "federation: your acceptance of $3 is signed with your owner key" >&2
                ;;
            refusals)
                # The latest refusals here (vllm-proxy /charter/review): their
                # check ids, categories, and whether they may be overridden.
                curl -sf -m 10 "http://127.0.0.1:18002/charter/review?limit=${3:-20}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
s = d.get("status", {})
print("mode %s; refused %s; overridden %s; judge unavailable %s" % (s.get("mode"), s.get("refused"), s.get("overridden"), s.get("guard_unavailable")))
for e in d.get("flagged", []):
    print("%s  %s  %-28s %s%s  %s" % (e.get("id"), e.get("origin"), e.get("category"),
          "absolute" if e.get("absolute") else "", " (overridden)" if e.get("overridden") else "",
          (e.get("text") or e.get("member") or "")[:70].replace("\n", " ")))' || die "vllm-proxy did not answer"
                ;;
            override)
                # The owner marks a refusal as wrong on this DGX (never one
                # in the charter'"'"'s core): signed with the owner key.
                [[ $# -eq 3 && $3 =~ ^[0-9a-f]{16}$ ]] || die "usage: charter override <check id> (charter refusals lists them)"
                [[ -f vllm_proxy_otp/federation/owner/owner.json ]] || die "no owner key: maintenance/owner.sh init (or the Owner tab) first"
                node=$(get_env FEDERATION_NAME)
                at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
                msg="fvllmp-charter-override|$node|$3|$at"
                if [[ ${CHARTER_MESSAGE:-0} == 1 ]]; then printf '%s\n' "$msg"; exit 0; fi
                source maintenance/owner.sh
                if [[ -z ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
                    [[ -t 0 ]] || die "an override is the owner's own act: run it in a terminal"
                    echo "Override the charter refusal $3 on $node: that instruction will run here."
                fi
                osig=$(owner_sign "$msg") || die "not signed: nothing changed"
                out=$(python3 -c 'import json,sys; print(json.dumps({"id": sys.argv[1], "at": sys.argv[2], "owner_signature": sys.argv[3]}))' "$3" "$at" "$osig" \
                      | curl -s -m 10 -w '\n%{http_code}' -H 'content-type: application/json' --data-binary @- "${FVLLMP_PROXY_URL:-http://127.0.0.1:18002}/charter/override")
                [[ ${out##*$'\n'} == 200 ]] || die "not overridden: ${out%$'\n'*}"
                echo "federation: refusal $3 overridden on $node" >&2
                ;;
            require-owner|require)
                # Always on since 2026-11-21: no owner takes part in the
                # federation without signing the charter (vllm_charter_accept).
                set_local "charter owner"
                set_local "charter required"
                [[ ${3:-on} == on ]] || die "the charter cannot be made optional: every owner signs it to take part in the federation"
                echo "federation: the charter, signed by each node's owner, is always required" >&2
                ;;
            retire)
                [[ $# -eq 3 && $3 =~ ^[0-9a-f]{64}$ ]] || die "usage: charter retire <hash>"
                [[ -f "$CHARTER_DIR/accepted/$3.json" ]] || die "not accepted here: $3"
                mkdir -p "$CHARTER_DIR/retired"
                mv "$CHARTER_DIR/accepted/$3.json" "$CHARTER_DIR/retired/"
                reload_proxy
                echo "federation: charter $3 no longer accepted here" >&2
                ;;
            mode)
                case "${3:-}" in
                    off)    set_local "charter mode" "{charter_mode, off}." ;;
                    shadow) set_local "charter mode" "{charter_mode, shadow}." ;;
                    enforce)
                        # Refusals start (docs/CHARTER-PLAN.md, C5): the teams on
                        # this DGX are told beforehand; a charter accepted here.
                        ls "$CHARTER_DIR"/accepted/*.json >/dev/null 2>&1 || die "no charter accepted here: nothing to enforce"
                        set_local "charter mode" "{charter_mode, enforce}." ;;
                    *) die "usage: charter mode off|shadow|enforce" ;;
                esac
                reload_proxy
                echo "federation: charter checks: $3" >&2
                ;;
            review)
                n=${3:-20}
                [[ $n =~ ^[0-9]+$ ]] || die "usage: charter review [count]"
                curl -sf -m 10 "http://127.0.0.1:18002/charter/review?limit=$n" | python3 -c '
import json, sys, time
d = json.load(sys.stdin); s = d["status"]
print("mode %s: %d checked, coder would refuse %d, guard %d, both %d, they disagree %d, skipped %d, errors %d"
      % (s["mode"], s["checked"], s["coder_would_refuse"], s["guard_would_refuse"], s["both_would_refuse"],
         s["judges_disagree"], s["skipped_busy"], s["judge_errors"]))
for e in d["flagged"]:
    c, g = e.get("coder", {}), e.get("guard", {})
    print("\n%s  %s  %s" % (time.strftime("%m-%d %H:%M", time.localtime(e["t"])), e.get("origin"), e.get("project")))
    print("  coder: %s %s | guard: %s %s" % (c.get("verdict", c.get("error")), c.get("category") or "", g.get("verdict", g.get("error")), g.get("category") or ""))
    if e.get("text"): print("  " + e["text"][:300].replace("\n", " "))' || echo "federation: vllm-proxy did not answer" >&2
                ;;
            *) die "usage: charter show|accept|list|verify|owner-sign <hash>|retire <hash>|mode off|shadow|enforce|refusals [n]|override <id>|review [n]" ;;
        esac
        ;;
    relay)
        RELAY_DIR=vllm_proxy_otp/federation/relay
        case "${2:-}" in
            consent)
                shift 2
                send=""; relay=no; serve=""
                while [[ $# -gt 0 ]]; do
                    case "$1" in
                        --send) send=${2:?--send m1,m2}; shift 2 ;;
                        --serve) serve=${2:?--serve m1,m2}; shift 2 ;;
                        --relay) relay=yes; shift ;;
                        *) die "usage: relay consent [--send m1,m2] [--relay] [--serve m1,m2]" ;;
                    esac
                done
                norm() { tr ',' '\n' <<<"$1" | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -; }
                send=$(norm "$send"); serve=$(norm "$serve")
                for m in ${send//,/ } ${serve//,/ }; do model_ok "$m"; done
                node=$(get_env FEDERATION_NAME); [[ -n $node ]] || die "no FEDERATION_NAME in .env"
                [[ -f $TLS/node.crt ]] || die "no certificate: tls init first"
                [[ -f vllm_proxy_otp/federation/owner/owner.json ]] || die "no owner key: maintenance/owner.sh init (or the Owner tab) first"
                cert=$(fingerprint "$TLS/node.crt" sha256)
                at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
                msg="fvllmp-relay-consent|$node|$cert|$send|$relay|$serve|$at"
                if [[ ${CONSENT_MESSAGE:-0} == 1 ]]; then printf '%s\n' "$msg"; exit 0; fi
                source maintenance/owner.sh
                if [[ -z ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
                    [[ -t 0 ]] || die "relay consent is the owner's decision: run it in a terminal"
                    echo "Relay consent for $node (docs/RELAY-DESIGN.md):"
                    echo "  send through relays: ${send:-nothing}"
                    echo "  relay for partners:  $relay"
                    echo "  serve relayed:       ${serve:-nothing}"
                    read -r -p "Type yes to sign it with your owner key: " ok
                    [[ $ok == yes ]] || die "not consented: nothing changed"
                fi
                sig=$(owner_sign "$msg") || die "not signed: nothing changed"
                mkdir -p "$RELAY_DIR"
                python3 - "$RELAY_DIR/consent.json" "$node" "$cert" "$send" "$relay" "$serve" "$at" "$sig" <<'PY'
import json, sys
f, node, cert, send, relay, serve, at, sig = sys.argv[1:]
lst = lambda s: [m for m in s.split(",") if m]
json.dump({"node": node, "cert_sha256": cert, "send": lst(send), "relay": relay == "yes",
           "serve": lst(serve), "at": at, "owner_sig": sig}, open(f + ".tmp", "w"), indent=2)
PY
                mv "$RELAY_DIR/consent.json.tmp" "$RELAY_DIR/consent.json"; chmod 644 "$RELAY_DIR/consent.json"
                echo "federation: relay consent signed; this DGX's relay card names it within a poll" >&2
                ;;
            share)
                [[ $# -eq 4 && $4 =~ ^[0-9]+$ ]] || die "usage: relay share <model> <slots>"
                model_ok "$3"
                if [[ $4 == 0 ]]; then set_local "relay share $3"
                else set_local "relay share $3" "{federation_relay_share, #{<<\"$3\">> => $4}}."; fi
                reload_proxy
                echo "federation: $4 slot(s) of $3 for relayed requests" >&2
                ;;
            list)
                # Discovery: this DGX listed for other owners to find, with
                # a contact and a region, signed with the owner key; passed on
                # by partners (federation_directory_hops). Nothing is trusted
                # or paired by it: pairing stays join.sh, by both owners.
                shift 2; contact="" region=""
                while [[ $# -gt 0 ]]; do
                    case "$1" in
                        --contact) contact=${2:-}; shift 2 ;;
                        --region) region=${2:-}; shift 2 ;;
                        *) die "usage: relay list --contact <how to reach the owner> --region <where>" ;;
                    esac
                done
                [[ -n $contact && ${#contact} -le 200 && $contact != *'|'* && $contact != *$'\n'* ]] || die "--contact: 1-200 characters, no |"
                [[ -n $region && ${#region} -le 40 && $region != *'|'* ]] || die "--region: 1-40 characters, no |"
                node=$(get_env FEDERATION_NAME)
                [[ -f vllm_proxy_otp/federation/owner/owner.json ]] || die "no owner key: maintenance/owner.sh init (or the Owner tab) first"
                cert=$(fingerprint "$TLS/node.crt" sha256)
                at=${FVLLMP_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
                msg="fvllmp-listing|$node|$cert|$contact|$region|$at"
                if [[ ${CONSENT_MESSAGE:-0} == 1 ]]; then printf '%s\n' "$msg"; exit 0; fi
                source maintenance/owner.sh
                if [[ -z ${FVLLMP_OWNER_SIGNATURE:-} ]]; then
                    [[ -t 0 ]] || die "listing is the owner's decision: run it in a terminal"
                    echo "List $node for other owners to find: contact \"$contact\", region \"$region\"."
                fi
                sig=$(owner_sign "$msg") || die "not signed: nothing changed"
                mkdir -p "$RELAY_DIR"
                python3 - "$RELAY_DIR/listing.json" "$node" "$cert" "$contact" "$region" "$at" "$sig" <<'PY'
import json, sys
f, node, cert, contact, region, at, sig = sys.argv[1:]
json.dump({"node": node, "cert_sha256": cert, "contact": contact, "region": region, "at": at, "owner_sig": sig},
          open(f + ".tmp", "w"), indent=2, ensure_ascii=False)
PY
                mv "$RELAY_DIR/listing.json.tmp" "$RELAY_DIR/listing.json"; chmod 644 "$RELAY_DIR/listing.json"
                echo "federation: $node listed; partners pass it on within a few polls" >&2
                ;;
            unlist)
                rm -f "$RELAY_DIR/listing.json"
                echo "federation: no longer listed (partners drop it when its card expires, within a day)" >&2
                ;;
            block|unblock)
                [[ $# -eq 3 ]] || die "usage: relay $2 <dgx>"
                name_ok "$3"
                mkdir -p "$RELAY_DIR"; touch "$RELAY_DIR/blocked"
                { grep -vx -- "$3" "$RELAY_DIR/blocked" || true; [[ $2 == block ]] && echo "$3"; } > "$RELAY_DIR/blocked.new"
                chmod 644 "$RELAY_DIR/blocked.new"; mv "$RELAY_DIR/blocked.new" "$RELAY_DIR/blocked"
                echo "federation: relay ${2}ed: $3" >&2
                ;;
            off)
                rm -f "$RELAY_DIR/consent.json"
                echo "federation: relay consent withdrawn" >&2
                ;;
            show)
                echo "# the owner's relay consent"
                cat "$RELAY_DIR/consent.json" 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); d.pop("owner_sig"); print(json.dumps(d, indent=2))' || echo "(none)"
                echo "# cards and routes (vllm-proxy /federation)"
                curl -sf -m 10 http://127.0.0.1:18002/federation | python3 -c '
import json, sys
r = json.load(sys.stdin).get("relay") or {}
o = r.get("own") or {}
print("this DGX:", o.get("node"), "| owner", o.get("owner"), "| consent", o.get("consent"))
for p in r.get("partners", []):
    c = p.get("card") or {}
    print("partner", p["name"], "| card", "none" if not c else ("ok" if c.get("matches_pin") else "NOT the pinned certificate"), "| consent", c.get("consent"))
for x in r.get("routes", []):
    print("route", x["model"], "->", x["to"], "via", ",".join(x["path"]), "| usable" if x["usable"] else "| not usable: " + "; ".join(x["why_not"]))
' || echo "(vllm-proxy not answering)"
                ;;
            *) die "usage: relay consent [--send m1,m2] [--relay] [--serve m1,m2] | share <model> <slots> | list --contact c --region r | unlist | block|unblock <dgx> | off | show" ;;
        esac
        ;;
    message)
        # Messages to other nodes' owners and applications (vllm_messages;
        # docs/MESSAGES-DESIGN.md). The owner's local API key: made on first
        # use, readable by this user only; the proxy holds its SHA-256.
        OKEY=${FVLLMP_OWNER_API_KEY:-$HOME/.config/fvllmp/owner-api.key}
        if [[ ! -s $OKEY ]]; then
            mkdir -p "$(dirname "$OKEY")"; chmod 700 "$(dirname "$OKEY")"
            ( umask 077; openssl rand -hex 32 > "$OKEY" )
        fi
        mkdir -p vllm_proxy_otp/federation
        tr -d '\n' < "$OKEY" | sha256sum | cut -d' ' -f1 > vllm_proxy_otp/federation/owner-api.key.new
        chmod 644 vllm_proxy_otp/federation/owner-api.key.new
        mv vllm_proxy_otp/federation/owner-api.key.new vllm_proxy_otp/federation/owner-api.key
        MURL=${FVLLMP_PROXY_URL:-http://127.0.0.1:18002}/messages
        mcurl() { curl -sS -m 20 -H "x-fvllmp-owner-key: $(tr -d '\n' < "$OKEY")" "$@"; }
        case "${2:-}" in
            send)
                shift 2
                [[ $# -ge 1 ]] || die "usage: message send <node> [--to owner|app:<name>] --subject <text> [--task <node>:<task id>] [--reply <id>]  (the text on stdin)"
                node=$1; shift; name_ok "$node"
                to=owner subject="" task="" reply=""
                while [[ $# -gt 0 ]]; do
                    case "$1" in
                        --to) to=${2:?}; shift 2 ;;
                        --subject) subject=${2:?}; shift 2 ;;
                        --task) task=${2:?}; shift 2 ;;
                        --reply) reply=${2:?}; shift 2 ;;
                        *) die "unknown option $1" ;;
                    esac
                done
                [[ -t 0 ]] && echo "message: type the text, end with Ctrl-D" >&2
                body=$(cat)
                out=$(python3 - "$node" "$to" "$subject" "$task" "$reply" "$body" <<'PY' | mcurl -X POST -H 'content-type: application/json' --data-binary @- -w '\n%{http_code}' "$MURL"
import json, sys
node, to, subject, task, reply, body = sys.argv[1:]
m = {"to_node": node, "to": to, "subject": subject, "body": body}
if task:
    n, _, i = task.partition(":")
    m["task"] = {"origin_node": n, "origin_id": i}
if reply:
    m["reply_to"] = reply
print(json.dumps(m))
PY
)
                [[ ${out##*$'\n'} == 200 ]] || die "not sent: ${out%$'\n'*} (vllm-proxy restarted since the key was made? recreate it)"
                echo "message: queued for $node ($(echo "${out%$'\n'*}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'))" >&2
                ;;
            list)
                box=${3:-all}
                [[ $box =~ ^(all|in|out)$ ]] || die "usage: message list [in|out]"
                mcurl "$MURL?box=$box" | python3 -c '
import json, sys, time
d = json.load(sys.stdin)
if "messages" not in d: sys.exit("message: " + str(d))
print("%d unread" % d["unread"])
for m in d["messages"]:
    when = time.strftime("%m-%d %H:%M", time.localtime(m["at"]))
    if m["box"] == "in":
        who = "from %s/%s" % (m["from_node"], m["from"]) + ("" if m.get("read") else "  *new*")
    else:
        who = "to %s/%s  [%s]" % (m["to_node"], m["to"], m.get("status"))
    t = m.get("task") or {}
    print("%s  %s  %s  %s%s" % (m["id"][:8], when, who, m.get("subject") or "(no subject)",
                                 "  (task %s:%s)" % (t["origin_node"], t["origin_id"][:8]) if t else ""))'
                ;;
            show)
                [[ $# -eq 3 ]] || die "usage: message show <id or its first characters>"
                mcurl "$MURL" | python3 -c '
import json, sys, time
want = sys.argv[1]
ms = [m for m in json.load(sys.stdin)["messages"] if m["id"].startswith(want)]
if len(ms) != 1: sys.exit("message: %d messages match %s" % (len(ms), want))
m = ms[0]
print("id:      %s" % m["id"])
print("from:    %s/%s" % (m["from_node"], m["from"]))
print("to:      %s/%s" % (m["to_node"], m["to"]))
print("at:      %s" % time.strftime("%Y-%m-%d %H:%M", time.localtime(m["at"])))
if m["box"] == "out": print("status:  %s" % m.get("status"))
if m.get("task"): print("task:    %s:%s" % (m["task"]["origin_node"], m["task"]["origin_id"]))
if m.get("reply_to"): print("reply to: %s" % m["reply_to"])
print("subject: %s\n" % m.get("subject", ""))
print(m.get("body", ""))
print(m["id"])' "$3" | { out=$(cat); echo "${out%$'\n'*}"; id=${out##*$'\n'}; mcurl -X POST -H 'content-type: application/json' -d "{\"ids\": [\"$id\"]}" "$MURL/read" >/dev/null 2>&1 || true; }
                ;;
            key)
                echo "message: the owner's API key is $OKEY (this user only); the proxy holds its hash" >&2
                ;;
            find)
                # A route to a node or an owner beyond what this node knows
                # (vllm_route_search: rings of 2, 4 and 6 hops; up to ~25 s).
                case "${3:-}" in
                    --owner) [[ ${4:-} =~ ^[0-9a-f]{64}$ ]] || die "usage: message find <node> | --owner <owner key sha256>"; q="owner=$4" ;;
                    "") die "usage: message find <node> | --owner <owner key sha256>" ;;
                    *) name_ok "$3"; q="node=$3" ;;
                esac
                mcurl -m 60 "$MURL/find?$q" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if "found" not in d: sys.exit("message: " + str(d))
if not d["found"]: print("not found within 6 hops (or its owner does not receive messages)")
for f in d["found"]:
    print("%s  owner %s  %d hop(s): %s  (%s)" % (f["node"], f.get("owner"), f["hops"], " -> ".join(f["route"]), f["how"]))'
                ;;
            *) die "usage: message send|list|show|find|key" ;;
        esac
        ;;
    callback-to)
        # This DGX is behind NAT: it keeps a channel open to this partner,
        # over which the partner hands it requests (vllm_callback). The
        # partner sets this DGX as peer callback://<this name>.
        [[ $# -eq 3 && ( $3 == on || $3 == off ) ]] || die "usage: callback-to <partner> on|off"
        name_ok "$2"
        cur=$( { sed -n 's/^{federation_callback_to, \[\(.*\)\]}\..*/\1/p' "$LOCAL" 2>/dev/null || true; } \
               | tr -d '<>" ' | tr ',' '\n' | sed '/^$/d')
        new=$( { echo "$cur" | grep -vx -- "$2" || true; if [[ $3 == on ]]; then echo "$2"; fi; } | sed '/^$/d' | sort -u)
        if [[ -z $new ]]; then set_local "callback to"
        else set_local "callback to" "{federation_callback_to, [$(echo "$new" | sed 's/.*/<<"&">>/' | paste -sd, -)]}."; fi
        reload_proxy
        echo "federation: callback channel to $2: $3 (recreate vllm-proxy to start or stop it)" >&2
        ;;
    show)
        echo "# members (names only)"
        sed -n 's/^{member, #{name => <<"\([^"]*\)">>.*/  \1/p' "$MEMBERS" 2>/dev/null || true
        echo "# $PEERS (tokens hidden)"
        sed 's/token => <<"[^"]*">>/token => <<"...">>/' "$PEERS" 2>/dev/null || echo "(none)"
        echo "# $LOCAL"
        cat "$LOCAL" 2>/dev/null || echo "(none: sys.config as committed)"
        ;;
    *)
        sed -n '2,114p' "$0"
        exit 1
        ;;
esac
