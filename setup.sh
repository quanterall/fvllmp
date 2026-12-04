#!/usr/bin/env bash
# FVLLMP: one command from a DGX Spark to a member of the federation
# (docs/GETTING-STARTED.md).
#
#   git clone https://github.com/quanterall/fvllmp.git
#   sudo bash fvllmp/setup.sh
#
# It runs six steps in order. Each checks what is already done and does only
# what is missing, so running it again resumes where it stopped. One step:
#
#   sudo bash setup.sh install    the node: models, memory, pearl, the gate,
#                                 the task runner (installer/install.sh)
#   sudo bash setup.sh owner      your owner key, protected by a passphrase
#   sudo bash setup.sh charter    read and sign the Charter; turn its check on
#   sudo bash setup.sh tasks      your node's test application, and the test
#                                 image partners' test tasks run with
#   sudo bash setup.sh join       join a partner: exchange cards, compare
#                                 fingerprints by phone, accept, finish
#   sudo bash setup.sh test       send a test task to a partner and see it run
#   sudo bash setup.sh status     where this node stands (changes nothing)
#
# Options (install): --name <node> --host <address>, and the installer's own
# (--skip-models, --from <stage>, ...). Asked for when needed and not given.
#
# What it never does on its own: lend your models, accept a partner, or run a
# partner's tasks beyond the small test image. Each of those it asks you first.
set -euo pipefail

U=fvllmp
REPO=/home/$U/dgx-spark
HERE=$(cd "$(dirname "$0")" && pwd)
STATE=/var/lib/fvllmp-install
# The test image: alpine, pinned by digest (multi-arch, arm64 included).
TEST_IMAGE=alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc
TEST_APP=fvllmp-test
TEST_LIMITS='"max_concurrent": 1, "max_cpus": 1, "max_ram_gb": 1, "max_disk_gb": 1, "max_seconds": 120, "max_upload_gb": 1'

C0=$'\e[0m' CB=$'\e[1;34m' CG=$'\e[32m' CY=$'\e[33m' CR=$'\e[31m'
step() { echo; echo "${CB}== $* ==${C0}"; }
ok()   { echo "${CG}[  ok  ]${C0} $*"; }
note() { echo "${CY}[ note ]${C0} $*"; }
die()  { echo "${CR}[ stop ]${C0} $*" >&2; exit 1; }
ask()  { local a; read -r -p "$1 " a; echo "$a"; }
yes_no() { local a; read -r -p "$1 [y/N] " a; [[ $a == [yY]* ]]; }
as_u() { runuser -u "$U" -- "$@"; }
in_repo() { runuser -u "$U" -- bash -c "cd '$REPO' && $*"; }
env_get() { [[ -f $REPO/.env ]] && sed -n "s/^$1=//p" "$REPO/.env" | tail -1 || true; }

[[ $EUID -eq 0 ]] || die "run it with sudo: sudo bash $0 ${*:-}"
[[ -t 0 ]] || die "run it in a terminal: some steps ask you to type (passphrases, fingerprints)"

CMD=all
case "${1:-}" in
    install|owner|charter|tasks|join|test|status|all) CMD=$1; shift ;;
    -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
INSTALL_ARGS=("$@")

# installed: the checkout has its .env and pearl answers (a node set up by
# hand, before the installer, has no .fvllmp-release; it counts too)
installed() { [[ -f $REPO/.env ]] && curl -sf -m 5 http://127.0.0.1:8500/health >/dev/null; }
version() { cat "$REPO/.fvllmp-release" 2>/dev/null || echo "git $(as_u git -C "$REPO" rev-parse --short=10 HEAD 2>/dev/null)"; }
need_installed() { installed || die "the node is not installed or not running yet: sudo bash $0 install"; }

# ── the task runner's owner API, on this node (as the gate calls it) ─────────
task_key() { sed -n 's/.*X-Fed-Tasks-Key "\([0-9a-f]*\)".*/\1/p' "$REPO/ui_gate/fed-tasks-key.inc" 2>/dev/null; }
owner_api() {   # method path [json body]
    local k; k=$(task_key); [[ -n $k ]] || die "no task key: the task runner is not installed (sudo bash $0 install)"
    curl -sf -m 60 -X "$1" "http://127.0.0.1:18101/owner/api/$2" -H "x-fed-tasks-key: $k" -H "x-fed-owner: 1" \
         -H "x-requested-with: fvllmp" ${3:+-H "content-type: application/json" --data "$3"}
}
policy_edit() {   # a python statement on p (the policy), then saved
    local cur new
    cur=$(owner_api GET state | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("policy") or {}))') \
        || die "could not read the task policy"
    new=$(python3 -c "import json,sys; p=json.loads(sys.argv[1]); $1; print(json.dumps(p))" "$cur")
    [[ $new == "$cur" ]] && return 0
    owner_api PUT policy "$new" >/dev/null || die "could not save the task policy"
}
# the partners: the peers this node has (joined by card, or set up by hand)
partners() { sed -n 's/.*{peer, #{name => <<"\([^"]*\)">>.*/\1/p' "$REPO/vllm_proxy_otp/federation/peers.config" 2>/dev/null | sort -u; }

# ── 1 install ────────────────────────────────────────────────────────────────
do_install() {
    step "1/6 install the node"
    # what this clone would install, as the installer names it
    local here; here="fvllmp-git-$(git -c safe.directory='*' -C "$HERE" rev-parse --short=10 HEAD 2>/dev/null)"
    local have; have=$(cat "$REPO/.fvllmp-release" 2>/dev/null || true)
    local args=("${INSTALL_ARGS[@]}")
    if installed && [[ -z $have ]]; then
        ok "FVLLMP runs here, set up by hand ($(version)); the installer does not touch it (update it with git pull and ./deploy.sh)"
        return
    fi
    if installed && [[ $have == "$here" && ${#args[@]} -eq 0 ]]; then
        ok "FVLLMP runs here: $have as $(env_get FEDERATION_NAME) ($(env_get FVLLMP_HOST))"
        return
    fi
    if [[ -n $have && $have != "$here" ]]; then
        yes_no "This node runs $have; this clone is $here. Upgrade it?" || { note "not upgraded"; return; }
        args+=(--upgrade)
    fi
    if [[ ! " ${args[*]} " =~ " --name " ]]; then
        local n; n=$(env_get FEDERATION_NAME)
        [[ -n $n ]] || n=$(ask "This node's name in the federation, for good (lowercase letters, digits, '-'; e.g. cellgen-1):")
        args+=(--name "$n")
    fi
    if [[ ! " ${args[*]} " =~ " --host " ]]; then
        local h; h=$(env_get FVLLMP_HOST)
        [[ -n $h ]] || h=$(ask "The address other nodes and your browser reach this node at (VPN or public):")
        args+=(--host "$h")
    fi
    bash "$HERE/installer/install.sh" "${args[@]}"
}

# ── 2 the owner key ──────────────────────────────────────────────────────────
do_owner() {
    step "2/6 your owner key"
    need_installed
    if [[ -f $REPO/vllm_proxy_otp/federation/owner/owner.json ]]; then
        ok "owner key: $(in_repo 'maintenance/owner.sh show' 2>&1 | head -1)"
        return
    fi
    cat <<'EOF'
  Your owner key signs what only you decide: the Charter, accepting a partner,
  changing this node's key. It is encrypted with a passphrase only you know:
  whoever runs this machine, a person or a program, cannot sign for you.
  Keep the passphrase safe; it cannot be recovered.
EOF
    local who; who=$(ask "Your name, as the owner of this node:")
    [[ -n $who ]] || die "a name, please"
    in_repo "maintenance/owner.sh init $(printf %q "$who")" || die "the owner key was not made"
    ok "owner key made"
}

# ── 3 the Charter ────────────────────────────────────────────────────────────
do_charter() {
    step "3/6 the Charter"
    need_installed
    [[ -f $REPO/vllm_proxy_otp/federation/owner/owner.json ]] || die "first your owner key: sudo bash $0 owner"
    local h; h=$(in_repo "python3 -c 'import sys; sys.path.insert(0, \"maintenance\"); import charter_chain as c; print(c.charter_hash(\"docs/charter\"))'")
    if [[ ! -f $REPO/vllm_proxy_otp/federation/charter/accepted/$h.json ]]; then
        cat <<EOF
  The Charter is the federation's rules, based on the Universal Declaration of
  Human Rights. Every owner signs it, and every member node checks each request
  against it. Read it before you sign:
      $REPO/docs/charter/CHARTER.md
  (also at https://github.com/quanterall/fvllmp/blob/main/docs/charter/CHARTER.md)
  Versions are accepted in turn, oldest first: you may be asked more than once.
EOF
        yes_no "Have you read it, and do you want to sign it now?" || die "nothing signed; run again when you have read it"
        local i out
        for i in 1 2 3 4 5 6 7 8; do
            out=$(in_repo "maintenance/federation.sh charter accept" 2>&1 | tee /dev/tty) || die "the Charter was not accepted"
            grep -q "already accepted" <<<"$out" && break
        done
    fi
    # acceptances made before the owner key: the owner signs them too
    local u
    for u in $(in_repo "maintenance/federation.sh charter verify" 2>&1 | sed -n 's/.*charter owner-sign \([0-9a-f]\{64\}\).*/\1/p'); do
        echo "  signing with your owner key an acceptance made before it (${u:0:12})"
        in_repo "maintenance/federation.sh charter owner-sign $u" || die "not signed"
    done
    ok "the Charter (version ${h:0:12}) is accepted and signed by you"
    if ! grep -q 'charter_mode, enforce' "$REPO/vllm_proxy_otp/federation/local.config" 2>/dev/null; then
        in_repo "maintenance/federation.sh charter mode enforce" || die "could not turn the Charter's check on"
    fi
    ok "every request is checked against the Charter (enforce)"
}

# ── 4 tasks: the test application and the test image ─────────────────────────
do_tasks() {
    step "4/6 tasks: your test application"
    need_installed
    systemctl is-active --quiet fvllmp-fed-tasks || die "the task runner is not running (journalctl -u fvllmp-fed-tasks)"
    local tok=/home/$U/.config/fvllmp/$TEST_APP.token
    if [[ ! -s $tok ]]; then
        local t; t=$(owner_api POST "local/$TEST_APP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])') \
            || die "could not create the test application"
        as_u mkdir -p "$(dirname "$tok")"; ( umask 077; printf '%s\n' "$t" > "$tok" ); chown "$U:$U" "$tok"
        ok "test application $TEST_APP (its token in $tok)"
    else
        ok "test application $TEST_APP"
    fi
    # it may send tasks to partners; nothing of it runs here (no images here),
    # so a test task always goes to a partner
    policy_edit "p.setdefault('local', {})['$TEST_APP'] = dict({$TEST_LIMITS}, images=[], federate=True)"
    ok "$TEST_APP sends its tasks to partners"
    # the image partners' test tasks run with here, held ahead
    owner_api POST images/pull "{\"image\": \"$TEST_IMAGE\"}" >/dev/null || note "could not pull the test image yet: partners' test tasks wait until it is here"
    ok "the test image is held here, for partners' test tasks you allow"
}

# ── 5 join a partner ─────────────────────────────────────────────────────────
do_join() {
    step "5/6 join a partner"
    need_installed
    local now; now=$(partners | tr '\n' ' ')
    [[ -n $now ]] && ok "joined already: $now"
    if [[ -n $now ]] && ! yes_no "Join another partner now?"; then return; fi
    cat <<EOF
  Joining is between you and the partner's owner, owner to owner. You exchange
  two files each, over any channel (mail, a messenger, a USB stick); neither
  holds a secret. And you compare fingerprints by phone or in person.
  No partner yet? docs/JOINING.md says how to find one.
EOF
    local out card me; me=$(env_get FEDERATION_NAME)
    out=$(in_repo "JOIN_OUT=/home/$U/fvllmp-join maintenance/join.sh card" 2>&1) || { echo "$out"; die "no card"; }
    card=/home/$U/fvllmp-join/$me.card.json
    echo
    echo "  1. Send your card to the partner's owner:  $card"
    echo "     and read them this fingerprint, by phone or in person:"
    echo "        $(tail -1 <<<"$out")"
    local theirs; theirs=$(ask "  2. The path of the card they sent you:")
    [[ -f $theirs ]] || die "no such file: $theirs"
    echo "     Now they read you their fingerprint; type its first 20 characters (five groups of four) when asked."
    in_repo "JOIN_OUT=/home/$U/fvllmp-join maintenance/join.sh accept $(printf %q "$theirs")" || die "not accepted (nothing changed)"
    local them; them=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["node"])' "$theirs")
    echo "  3. Send them your reply:  /home/$U/fvllmp-join/$me-to-$them.reply.json"
    local reply; reply=$(ask "  4. The path of the reply they sent you:")
    [[ -f $reply ]] || die "no such file: $reply"
    in_repo "maintenance/join.sh finish $(printf %q "$reply")" || die "not finished"
    ok "joined $them"
    echo "  Joining lends nothing. You decide what $them may do here."
    if yes_no "Allow $them to run the small test image here (1 CPU, 1 GB, 2 minutes per task, no network)?"; then
        policy_edit "p.setdefault('peers', {})['$them'] = dict({$TEST_LIMITS}, accept=True, images=sorted(set(p.get('peers', {}).get('$them', {}).get('images', []) + ['$TEST_IMAGE'])))"
        ok "$them may run the test image here"
    fi
    note "lending model slots is a separate choice: maintenance/federation.sh lend <model> <slots>"
}

# ── 6 a test task ────────────────────────────────────────────────────────────
do_test() {
    step "6/6 a test task to a partner"
    need_installed
    local tok=/home/$U/.config/fvllmp/$TEST_APP.token
    [[ -s $tok ]] || die "first the test application: sudo bash $0 tasks"
    [[ -n $(partners) ]] || die "no partner joined yet: sudo bash $0 join"
    echo "  Partners: $(partners | tr '\n' ' '). The task goes to one that allows the test image and has room."
    local me id; me=$(env_get FEDERATION_NAME)
    id=$(curl -sf -m 30 -X POST http://127.0.0.1:18100/ga4gh/tes/v1/tasks -H "Authorization: Bearer $(cat "$tok")" \
         -H 'content-type: application/json' --data "$(python3 -c '
import json, sys
print(json.dumps({"name": "federation test from " + sys.argv[1],
  "description": "a test of the federation: writes a greeting and the time; no data, no network",
  "outputs": [{"path": "/work/out/hello.txt"}],
  "resources": {"cpu_cores": 1, "ram_gb": 1, "disk_gb": 1},
  "executors": [{"image": sys.argv[2], "command": ["sh", "-c", "echo hello from the federation, sent by " + sys.argv[1] + " > /work/out/hello.txt; date -u >> /work/out/hello.txt"]}]}))' "$me" "$TEST_IMAGE")" \
         | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])') || die "the task was refused: sudo bash $0 status, and the partner's policy"
    echo "  task $id sent; waiting (up to 5 minutes)"
    local st t
    for _ in $(seq 1 60); do
        t=$(curl -sf -m 10 "http://127.0.0.1:18100/ga4gh/tes/v1/tasks/$id?view=FULL" -H "Authorization: Bearer $(cat "$tok")") || true
        st=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' <<<"$t" 2>/dev/null || true)
        case $st in COMPLETE|EXECUTOR_ERROR|SYSTEM_ERROR|CANCELED) break ;; esac
        sleep 5
    done
    [[ $st == COMPLETE ]] || die "the task ended as ${st:-unknown}: $(python3 -c 'import json,sys; t=json.load(sys.stdin); print(json.dumps(t.get("logs", t))[:400])' <<<"$t" 2>/dev/null)"
    local where out
    where=$(python3 -c 'import json,sys; u=json.load(sys.stdin).get("usage") or {}; print(u.get("ran_on_label") or u.get("ran_on") or "this node")' <<<"$t")
    out=$(python3 -c 'import json,sys; t=json.load(sys.stdin); print([o["url"][7:] for l in t.get("logs",[]) for o in l.get("outputs",[])][0])' <<<"$t")
    ok "the task ran on $where"
    echo "  its output, fetched back and verified by its hash:"
    curl -sf -m 30 "http://127.0.0.1:18100/fed/data/sha256/$out" -H "Authorization: Bearer $(cat "$tok")" | sed 's/^/    /'
}

# ── status ───────────────────────────────────────────────────────────────────
do_status() {
    step "where this node stands"
    if installed; then ok "installed: $(version), $(env_get FEDERATION_NAME) at $(env_get FVLLMP_HOST)"; else note "not installed, or not running (step install)"; return; fi
    [[ -f $REPO/vllm_proxy_otp/federation/owner/owner.json ]] && ok "owner key" || note "no owner key (step owner)"
    local h; h=$(in_repo "python3 -c 'import sys; sys.path.insert(0, \"maintenance\"); import charter_chain as c; print(c.charter_hash(\"docs/charter\"))'")
    [[ -f $REPO/vllm_proxy_otp/federation/charter/accepted/$h.json ]] && ok "the Charter accepted (${h:0:12})" || note "the Charter (${h:0:12}) not accepted yet (step charter)"
    grep -q 'charter_mode, enforce' "$REPO/vllm_proxy_otp/federation/local.config" 2>/dev/null && ok "the Charter's check: enforce" || note "the Charter's check is not on (step charter)"
    [[ -s /home/$U/.config/fvllmp/$TEST_APP.token ]] && ok "test application $TEST_APP" || note "no test application (step tasks)"
    local p; p=$(partners | tr '\n' ' ')
    [[ -n $p ]] && ok "partners: $p" || note "no partner yet (step join)"
    in_repo "maintenance/join.sh status" 2>/dev/null | sed 's/^/    /'
}

case $CMD in
    install) do_install ;;
    owner)   do_owner ;;
    charter) do_charter ;;
    tasks)   do_tasks ;;
    join)    do_join ;;
    test)    do_test ;;
    status)  do_status ;;
    all)
        do_install; do_owner; do_charter; do_tasks; do_join
        if [[ -n $(partners) ]] && yes_no "Send a test task to a partner now? (They must have allowed the test image for you.)"; then do_test; fi
        echo; ok "done. sudo bash $0 status shows where this node stands; docs/GETTING-STARTED.md what to do next"
        ;;
esac
