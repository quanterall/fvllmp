#!/usr/bin/env bash
# FVLLMP lab node installer (docs/LAB-NODE.md).
#
# Run by the lab, on its own DGX Spark, either from a clone of the repository
# (it builds the images on this machine) or from an unpacked release
# directory (images included):
#
#   git clone https://github.com/quanterall/fvllmp.git
#   sudo bash fvllmp/installer/install.sh --name <node> --host <address> [options]
#   sudo bash <release>/install.sh --name <node> --host <address> [options]
#
#   --name <node>     this node's id in the federation: lowercase letters,
#                     digits and '-', e.g. cellgen-1. It never changes later.
#   --host <address>  the address other nodes and browsers reach this node at
#                     (its VPN or public address)
#   --check           only stage 1: check the machine and the release, change nothing
#   --upgrade         this node already runs FVLLMP: move it to this release
#                     (fetched from a partner with fetch.sh and checked), or to
#                     this clone's commit; the node's name, .env, keys,
#                     certificates and state are kept
#   --allow-downgrade with --upgrade: to an older release than it runs
#   --from <stage>    start at this stage (1-9), after fixing what stopped a run
#   --skip-models     do not download models (they are already in place)
#
# Stages; each checks what is there first and does only what is missing, so
# running the installer again is safe:
#   1 preflight   machine (arm64, GPU, memory, disk), the release's checksums
#                 (from a clone: its commit)
#   2 runtime     Docker, the NVIDIA runtime, rootless Docker for the task runner
#   3 source      the fvllmp user, FVLLMP in /home/fvllmp/dgx-spark
#   4 images      docker load of the release's images (from a clone: built
#                 here, and the public ones pulled)
#   5 models      the models in models.lock, from Hugging Face, pinned by commit
#   6 configure   .env, the gate login, the federation token and certificate
#   7 start       charter guard, vision, coder (each healthy, with its memory free);
#                 then deploy.sh --no-build: embedder, agent memory, vllm-proxy,
#                 pearl (with its admin token), the dashboard, the gate
#   8 tasks       the federation task runner (fed_tasks_otp/install.sh) and
#                 the Owner page (owner_agent_otp/install.sh); from a clone,
#                 both built here in an Erlang container
#   9 tests       each model answers; pearl, the proxy and the task runner respond
#
# An upgrade runs the same stages: only what changed is done (new or changed
# source files, images and models; .env gains the template's new keys, keeps
# every value; services whose image or configuration changed are recreated,
# each waited on until healthy; the task runner and the owner agent are
# installed again). A release file changed on this node is kept beside the new
# one as <file>.local-<old version> (installer/release_source.sh).
#
# What it does not do: install or change the NVIDIA driver, DGX OS, the VPN,
# or join the federation. Joining is its own step, with both owners' consent
# and the charter signed by this node's owner (docs/LAB-NODE.md, "Joining").
set -euo pipefail

NAME="" HOST="" CHECK=0 FROM=1 SKIP_MODELS=0 UPGRADE=0 DOWNGRADE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --name) NAME="$2"; shift 2 ;;
        --host) HOST="$2"; shift 2 ;;
        --check) CHECK=1; shift ;;
        --from) FROM="$2"; shift 2 ;;
        --skip-models) SKIP_MODELS=1; shift ;;
        --upgrade) UPGRADE=1; shift ;;
        --allow-downgrade) DOWNGRADE=1; shift ;;
        -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

REL=$(cd "$(dirname "$0")" && pwd)
# From a clone: installer/ inside a git checkout, and no release files.
# The release's other files (models.lock, lab.env.template, env_merge.sh) are
# here in installer/ either way.
SRC=0
# root reading a clone another user owns (git refuses otherwise). Only for
# commands run in that repository: a local clone or fetch starts a second git
# that drops this setting, so those go through a bundle (to_bundle).
G() { git -c safe.directory='*' "$@"; }
to_bundle() {   # the checkout's HEAD as a bundle file, readable by anyone
    local b; b=$(mktemp --suffix=.bundle); chmod 644 "$b"
    G -C "$CHECKOUT" bundle create -q "$b" HEAD >/dev/null 2>&1 || { rm -f "$b"; return 1; }
    echo "$b"
}
if [[ ! -f $REL/SHA256SUMS && -e $REL/../.git ]]; then
    SRC=1
    CHECKOUT=$(cd "$REL/.." && pwd)
    COMMIT=$(G -C "$CHECKOUT" rev-parse HEAD 2>/dev/null) || { echo "$CHECKOUT is not a readable git checkout" >&2; exit 1; }
    VERSION="fvllmp-git-${COMMIT:0:10}"
else
    VERSION=$(cut -d' ' -f1 "$REL/VERSION" 2>/dev/null || echo '?')
fi
U=fvllmp
UHOME=/home/$U
REPO=$UHOME/dgx-spark
MODELS=$UHOME/models
STATE=/var/lib/fvllmp-install
LOG=$STATE/install.log

C0=$'\e[0m' CB=$'\e[34m' CG=$'\e[32m' CY=$'\e[33m' CR=$'\e[31m'
stage() { echo; echo "${CB}== stage $1: $2 ==${C0}"; }
ok()    { echo "${CG}[  ok  ]${C0} $*"; }
warn()  { echo "${CY}[ warn ]${C0} $*"; }
die()   { echo "${CR}[ stop ]${C0} $*"; echo "Fix it, then run again with: --from $CUR"; exit 1; }
as_u()  { runuser -u "$U" -- "$@"; }
in_repo() { runuser -u "$U" -- bash -c "cd '$REPO' && $*"; }
CUR=1
run() { [[ $1 -ge $FROM ]]; }

[[ $EUID -eq 0 ]] || { echo "run it with sudo" >&2; exit 1; }
[[ $NAME =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || { echo "--name: 2-31 lowercase letters, digits, '-' (e.g. cellgen-1)" >&2; exit 2; }
[[ -n $HOST ]] || { echo "--host: the address other nodes reach this node at" >&2; exit 2; }
if [[ $CHECK -eq 0 ]]; then   # --check leaves no trace
    mkdir -p "$STATE"; chmod 700 "$STATE"
    exec > >(tee -a "$LOG") 2>&1
fi
echo "fvllmp install $(date -Is) release $VERSION name=$NAME host=$HOST from=$FROM"

# ── 1 preflight ──────────────────────────────────────────────────────────────
CUR=1
if run 1; then
    stage 1 "preflight"
    [[ $(uname -m) == aarch64 ]] || die "this is $(uname -m); FVLLMP lab nodes are arm64 (DGX Spark)"
    ok "arm64"
    command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1 \
        || die "nvidia-smi does not work: the NVIDIA driver is DGX OS's job; this installer does not touch it"
    ok "GPU: $(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"
    mem=$(awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo)
    [[ $mem -ge 110 ]] || die "memory ${mem} GB; a lab node needs about 120 GB (DGX Spark)"
    ok "memory ${mem} GB"
    if [[ $SRC -eq 1 ]]; then
        [[ -z $(G -C "$CHECKOUT" status --porcelain --untracked-files=no) ]] \
            || warn "the clone has local changes; they are installed too"
        ok "from the clone at $CHECKOUT, commit ${COMMIT:0:10}"
    else
        [[ -f $REL/SHA256SUMS && -f $REL/models.lock && -f $REL/source.tar.gz ]] \
            || die "$REL is not a release directory (no SHA256SUMS, models.lock or source.tar.gz)"
        ( cd "$REL" && sha256sum --quiet -c SHA256SUMS ) || die "the release's checksums do not match: copy it again"
        ok "release $VERSION intact"
    fi
    if [[ $SRC -eq 0 && -f $REL/release.sh && -f $REL/RELEASE.json ]]; then
        # Who vouches for it (MANIFEST.md, principle 8): compare each node's
        # fingerprint with what its owner reads out to you.
        bash "$REL/release.sh" verify "$REL" | sed 's/^/         /' || die "an endorsement of this release does not check: do not install it"
        ls "$REL"/endorsements/*.json >/dev/null 2>&1 || warn "no node has endorsed this release yet"
    fi
    need=30   # images, unpacked, and room to work
    [[ $SRC -eq 1 ]] && need=60   # building them: the build cache and base images too
    while read -r dir repo rev gb role; do
        [[ $dir == \#* || -z $dir ]] && continue
        [[ -f $MODELS/$dir/.fvllmp-revision && $(cat "$MODELS/$dir/.fvllmp-revision") == "$rev" ]] || need=$((need + gb))
    done < "$REL/models.lock"
    mkdir -p "$UHOME" 2>/dev/null || true
    free=$(df -BG --output=avail "$UHOME" | tail -1 | tr -dc 0-9)
    [[ $free -ge $need ]] || die "free disk at $UHOME: ${free} GB; needed: about ${need} GB"
    ok "disk: ${free} GB free, about ${need} GB needed"
    if [[ $SKIP_MODELS -eq 0 ]]; then
        curl -sfI -m 10 https://huggingface.co >/dev/null || die "huggingface.co is not reachable (models download from there); or use --skip-models"
        ok "huggingface.co reachable"
    fi
    if grep -q TO-CONFIRM "$REL/models.lock"; then
        [[ $SKIP_MODELS -eq 1 ]] && warn "models.lock has an unconfirmed repository (TO-CONFIRM)" \
            || die "models.lock has an unconfirmed repository (TO-CONFIRM): this release is not ready for labs"
    fi
    ver=$VERSION
    have=$(cat "$REPO/.fvllmp-release" 2>/dev/null || true)
    if [[ $UPGRADE -eq 1 ]]; then
        [[ -n $have ]] || die "--upgrade: no FVLLMP release installed in $REPO (install it without --upgrade)"
        [[ $have != "$ver" ]] || die "--upgrade: $REPO already runs $ver"
        # fvllmp-YYYY.MM.DD-<commit>: by date; a clone's commit: by git history
        if [[ $SRC -eq 1 ]]; then
            [[ $have != fvllmp-git-* ]] || G -C "$CHECKOUT" merge-base --is-ancestor "${have#fvllmp-git-}" "$COMMIT" 2>/dev/null \
                || [[ $DOWNGRADE -eq 1 ]] || die "--upgrade: $ver does not follow $have (--allow-downgrade to go anyway)"
        else
            [[ ${ver:7:10} > ${have:7:10} || $DOWNGRADE -eq 1 ]] \
                || die "--upgrade: $ver is not newer than $have (--allow-downgrade to go back)"
        fi
        ok "upgrade: $have -> $ver"
        ch=""
        [[ $SRC -eq 0 ]] && ch=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("charter_hash", ""))' "$REL/RELEASE.json" 2>/dev/null || true)
        if [[ -n $ch && ! -f $REPO/vllm_proxy_otp/federation/charter/accepted/$ch.json ]]; then
            warn "this release's charter version (${ch:0:12}) is not accepted here yet: the node keeps working under the versions it accepted; accept it on the Owner page (Step 4) when ready"
        fi
    elif [[ -n $have ]]; then
        [[ $have == "$ver" ]] || die "$REPO runs $have; to move it to $ver, run with --upgrade"
    fi
    [[ $CHECK -eq 1 ]] && { echo; ok "check done; nothing was changed"; exit 0; }
fi

# ── 2 runtime ────────────────────────────────────────────────────────────────
CUR=2
if run 2; then
    stage 2 "container runtime"
    command -v docker >/dev/null && systemctl is-active --quiet docker \
        || die "Docker is not installed or not running (DGX OS ships it: 'systemctl enable --now docker')"
    docker compose version >/dev/null 2>&1 || die "the Docker compose plugin is missing (apt-get install docker-compose-plugin)"
    docker info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' | grep -qw nvidia \
        || die "Docker has no 'nvidia' runtime: install the NVIDIA Container Toolkit and run 'nvidia-ctk runtime configure --runtime=docker'"
    ok "Docker $(docker version -f '{{.Server.Version}}'), compose, nvidia runtime"
    for p in jq curl zstd openssl python3-venv; do
        dpkg -s "$p" >/dev/null 2>&1 || missing+=" $p"
    done
    if [[ -n ${missing:-} ]]; then
        apt-get install -y -q $missing >/dev/null || die "could not install:$missing"
        ok "installed:$missing"
    fi
    # The task runner's rootless Docker: the extras at EXACTLY the installed
    # docker-ce version, so apt never upgrades (and restarts) the main Docker.
    if ! command -v dockerd-rootless-setuptool.sh >/dev/null || ! command -v newuidmap >/dev/null; then
        v=$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null) || die "docker-ce is not from Docker's apt repository; install docker-ce-rootless-extras and uidmap by hand"
        if apt-get install -s -y "docker-ce-rootless-extras=$v" uidmap 2>/dev/null | grep -E '^Inst docker-ce |^Inst containerd' ; then
            die "installing the rootless extras would upgrade Docker itself (see above); do it in a maintenance window, then --from 2"
        fi
        apt-get install -y -q "docker-ce-rootless-extras=$v" uidmap >/dev/null || die "could not install docker-ce-rootless-extras=$v uidmap"
        ok "rootless Docker extras $v"
    fi
    ok "rootless Docker available for the task runner"
fi

# ── 3 source ─────────────────────────────────────────────────────────────────
CUR=3
if run 3; then
    stage 3 "the fvllmp user and FVLLMP's source"
    if ! id "$U" >/dev/null 2>&1; then
        useradd --create-home --shell /bin/bash "$U"
        ok "user $U created"
    fi
    usermod -aG docker "$U"
    chmod 750 "$UHOME"
    ver=$VERSION
    if [[ -d $REPO && $(cat "$REPO/.fvllmp-release" 2>/dev/null) == "$ver" ]]; then
        ok "FVLLMP $ver already in $REPO"
    elif [[ $SRC -eq 1 ]]; then
        # A clone of the clone, owned by fvllmp; its origin stays where the
        # clone came from (GitHub), so `git pull` there updates the node.
        origin=$(G -C "$CHECKOUT" remote get-url origin 2>/dev/null || true)
        if [[ $CHECKOUT == "$REPO" ]]; then
            chown -R "$U:$U" "$REPO"
        elif [[ -d $REPO/.git ]]; then
            [[ $UPGRADE -eq 1 ]] || die "$REPO holds another version: run with --upgrade"
            b=$(to_bundle) || die "could not read $CHECKOUT"
            as_u git -C "$REPO" fetch -q "$b" HEAD || { rm -f "$b"; die "could not fetch $COMMIT from $CHECKOUT"; }
            rm -f "$b"
            as_u git -C "$REPO" merge -q --ff-only "$COMMIT" || die "$REPO has local commits; update it by hand (git pull), then --from 4"
        elif [[ -d $REPO ]]; then
            die "$REPO exists and is not a git checkout (a release's source?): move it aside first"
        else
            b=$(to_bundle) || die "could not read $CHECKOUT"
            mkdir -p "$REPO" && chown "$U:$U" "$REPO"
            as_u git -c advice.detachedHead=false clone -q "$b" "$REPO" || { rm -f "$b"; die "could not clone $CHECKOUT into $REPO"; }
            rm -f "$b"
            as_u git -C "$REPO" checkout -q -B main "$COMMIT"
            if [[ -n $origin ]]; then   # `git pull` there: main from where the clone came from
                as_u git -C "$REPO" remote set-url origin "$origin"
                as_u git -C "$REPO" config branch.main.remote origin
                as_u git -C "$REPO" config branch.main.merge refs/heads/main
            else
                as_u git -C "$REPO" remote remove origin
            fi
        fi
        echo "$ver" | as_u tee "$REPO/.fvllmp-release" >/dev/null
        ok "FVLLMP at ${COMMIT:0:10} in $REPO${origin:+ (origin $origin)}"
    else
        if [[ -d $REPO ]]; then
            [[ $UPGRADE -eq 1 ]] || die "$REPO holds another release: run with --upgrade"
            as_u bash "$REL/release_source.sh" upgrade "$REL" "$REPO" 2>&1 | sed 's/^/  /' || die "the source could not be upgraded"
        else
            as_u bash "$REL/release_source.sh" install "$REL" "$REPO" 2>&1 | sed 's/^/  /' || die "the source could not be installed"
        fi
        ok "FVLLMP $ver in $REPO"
    fi
fi

# ── 4 images ─────────────────────────────────────────────────────────────────
CUR=4
if run 4; then
    stage 4 "images"
    if [[ $SRC -eq 1 ]]; then
        echo "  building FVLLMP's images (the first time, about 20 minutes)"
        in_repo "docker compose build -q" > "$STATE/build.log" 2>&1 || die "docker compose build failed: $STATE/build.log"
        ok "FVLLMP's images built"
        in_repo "docker compose pull -q --ignore-buildable" >> "$STATE/build.log" 2>&1 || die "docker compose pull failed: $STATE/build.log"
        ok "the public images pulled"
    else
    while read -r img file; do
        if docker image inspect "$img" >/dev/null 2>&1; then ok "$img (already loaded)"; continue; fi
        zstd -dc "$REL/$file" | docker load -q >/dev/null || die "docker load of $file failed"
        ok "$img"
    done < "$REL/images.txt"
    fi
fi

# ── 5 models ─────────────────────────────────────────────────────────────────
CUR=5
if run 5 && [[ $SKIP_MODELS -eq 0 ]]; then
    stage 5 "models (from Hugging Face, pinned by commit)"
    as_u mkdir -p "$MODELS"
    VENV=$UHOME/.local/share/fvllmp/hf
    if [[ ! -x $VENV/bin/hf ]]; then
        as_u python3 -m venv "$VENV"
        as_u "$VENV/bin/pip" install -q 'huggingface_hub[cli]>=0.34,<2' || die "could not install the Hugging Face client"
    fi
    while read -r dir repo rev gb role; do
        [[ $dir == \#* || -z $dir ]] && continue
        if [[ $(cat "$MODELS/$dir/.fvllmp-revision" 2>/dev/null) == "$rev" ]]; then ok "$role: $dir (already at ${rev:0:8})"; continue; fi
        [[ $repo == TO-CONFIRM ]] && die "$role: $dir has no confirmed repository in models.lock"
        echo "  $role: $repo @ ${rev:0:8}, about $gb GB (resumes if interrupted)"
        as_u "$VENV/bin/hf" download "$repo" --revision "$rev" --local-dir "$MODELS/$dir" --quiet >/dev/null \
            || die "$role: download of $repo failed"
        echo "$rev" | as_u tee "$MODELS/$dir/.fvllmp-revision" >/dev/null
        ok "$role: $dir"
    done < "$REL/models.lock"
fi

# ── 6 configure ──────────────────────────────────────────────────────────────
CUR=6
if run 6; then
    stage 6 "configuration"
    if [[ ! -f $REPO/.env ]]; then
        sed -e "s/@NODE@/$NAME/" -e "s/@HOST@/$HOST/" "$REL/lab.env.template" | as_u tee "$REPO/.env" >/dev/null
        ok ".env written"
    else
        grep -q "^FEDERATION_NAME=$NAME$" "$REPO/.env" || die ".env exists with another FEDERATION_NAME; a node's name never changes"
        added=$(as_u bash "$REL/env_merge.sh" "$REL/lab.env.template" "$REPO/.env" "$NAME" "$HOST" | tr '\n' ' ')
        ok ".env kept${added:+; added from this release: $added}"
    fi
    if ! grep -q '^FALKORDB_BROWSER_SECRET=' "$REPO/.env"; then
        echo "FALKORDB_BROWSER_SECRET=$(openssl rand -hex 32)" | as_u tee -a "$REPO/.env" >/dev/null
    fi
    chmod 600 "$REPO/.env"
    in_repo "maintenance/ui_gate_password.sh --keep" >/dev/null 2>&1 || in_repo "maintenance/ui_gate_password.sh" >/dev/null \
        || die "the gate login could not be written"
    ok "gate login (the password is in $REPO/.env as UI_GATE_PASSWORD)"
    in_repo "maintenance/federation.sh init" >/dev/null 2>&1 || die "federation.sh init failed"
    in_repo "maintenance/federation.sh tls init" >/dev/null 2>&1 || die "federation.sh tls init failed"
    ok "federation token, this node's certificate"
    # pearl and vllm-proxy name the vision model Qwen2.5-VL-7B-Instruct (their
    # sys.config); a node serving another one gets an alias in its own
    # local.config, so pictures sent through pearl reach what it serves.
    vs=$(sed -n 's/^VLLM_VISION_SERVED_NAME=//p' "$REPO/.env" | tail -1)
    L=$REPO/vllm_proxy_otp/federation/local.config
    if [[ -n $vs && $vs != Qwen2.5-VL-7B-Instruct ]]; then
        line="{model_registry, #{<<\"Qwen2.5-VL-7B-Instruct\">> => #{endpoint => <<\"http://vllm-server-vision:8005\">>, model => <<\"$vs\">>}}}."
        { grep -v '%% vision served as$' "$L" 2>/dev/null || true; printf '%s  %%%% vision served as\n' "$line"; } | as_u tee "$L.new" >/dev/null
        chmod 644 "$L.new" && as_u mv "$L.new" "$L"
        ok "the vision model, served as $vs, answers to pearl's name for it"
    fi
    as_u mkdir -p "$UHOME/.local/state/fvllmp"
    echo fvllmp | as_u tee "$UHOME/.local/state/fvllmp/mode" >/dev/null
fi

# ── 7 start ──────────────────────────────────────────────────────────────────
CUR=7
wait_healthy() {   # name, minutes
    local s
    for _ in $(seq 1 $(( $2 * 6 ))); do
        s=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null || echo missing)
        [[ $s == healthy ]] && return 0
        [[ $s == exited || $s == dead ]] && return 1
        sleep 10
    done
    return 1
}
if run 7; then
    stage 7 "start: the models (each healthy before the next), then the rest"
    # name  minutes  GB free it needs to start (its share of memory and a margin)
    while read -r svc mins gb; do
        if [[ $UPGRADE -eq 1 && $(docker inspect -f '{{.State.Health.Status}}' "$svc" 2>/dev/null) == healthy ]]; then
            # compose recreates it only if its image or configuration changed
            in_repo "docker compose up -d --no-deps $svc" >/dev/null 2>&1 || die "docker compose could not update $svc"
            sleep 5
            wait_healthy "$svc" "$mins" || die "$svc did not become healthy after the upgrade: docker logs --tail 50 $svc"
            ok "$svc (up to date)"; continue
        fi
        if [[ $(docker inspect -f '{{.State.Health.Status}}' "$svc" 2>/dev/null) == healthy ]]; then ok "$svc (running)"; continue; fi
        avail=$(awk '/MemAvailable/ {printf "%d", $2/1048576}' /proc/meminfo)
        [[ $avail -ge $gb ]] || die "$svc needs about $gb GB free; $avail GB are (stop what else uses the memory)"
        echo "  starting $svc (up to $mins min)"
        in_repo "docker compose up -d --no-deps $svc" >/dev/null 2>&1 || die "docker compose could not start $svc"
        wait_healthy "$svc" "$mins" || die "$svc did not become healthy: docker logs --tail 50 $svc"
        ok "$svc"
    done <<'EOF'
vllm-guard          10   12
vllm-server-vision  15   32
vllm-server         45   66
EOF
    # The rest in deploy.sh's order, each checked healthy: embedder, agent
    # memory, vllm-proxy, hybrid-memory-proxy, pearl (its admin token is made
    # there), the dashboard and the gate; then its smoke tests.
    echo "  deploy.sh --no-build (embedder, agent memory, vllm-proxy, pearl, dashboard, gate)"
    in_repo "./deploy.sh --no-build" > "$STATE/deploy.log" 2>&1 \
        || die "deploy.sh stopped; its output: $STATE/deploy.log (tail -40)"
    ok "embedder, agent memory, vllm-proxy, pearl, dashboard, gate"
fi

# ── 8 tasks ──────────────────────────────────────────────────────────────────
CUR=8
if run 8; then
    stage 8 "the federation task runner"
    FT=$REL/fed_tasks.tar.gz OA=$REL/owner_agent.tar.gz
    if [[ $SRC -eq 1 ]]; then
        # OTP releases with their own runtime, built in Erlang's image as fvllmp
        for app in fed_tasks owner_agent; do
            docker run --rm -u "$(id -u $U):$(id -g $U)" -e HOME=/tmp -v "$REPO/${app}_otp:/src" -w /src \
                erlang:27 rebar3 tar > "$STATE/build-$app.log" 2>&1 || die "building $app failed: $STATE/build-$app.log"
        done
        FT=$(ls "$REPO"/fed_tasks_otp/_build/default/rel/fed_tasks/fed_tasks-*.tar.gz | tail -1)
        OA=$(ls "$REPO"/owner_agent_otp/_build/default/rel/owner_agent/owner_agent-*.tar.gz | tail -1)
        ok "task runner and Owner page built"
    fi
    bash "$REPO/fed_tasks_otp/install.sh" "$FT" "$REPO/fed_tasks_otp/fvllmp-fed-tasks.service" "$NAME" "$REPO" \
        | sed 's/^/  /' || die "the task runner's install failed"
    ok "task runner (it takes no tasks until the owner allows them)"
    if [[ -f $OA ]]; then
        bash "$REPO/owner_agent_otp/install.sh" "$OA" "$REPO" | sed 's/^/  /' \
            || die "the owner agent's install failed"
        ok "owner agent (the Owner page, https://$HOST:9240/)"
    fi
fi

# ── 9 tests ──────────────────────────────────────────────────────────────────
CUR=9
chat() {   # port model -> the answer's text
    curl -s -m 120 "http://127.0.0.1:$1/v1/chat/completions" -H 'Content-Type: application/json' \
        -d "{\"model\":\"$2\",\"max_tokens\":8,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the word ready.\"}]}" \
        | jq -r '.choices[0].message.content // empty'
}
if run 9; then
    stage 9 "tests"
    coder=$(grep -m1 '^VLLM_SERVED_NAME=' "$REPO/.env" | cut -d= -f2)
    vision=$(grep -m1 '^VLLM_VISION_SERVED_NAME=' "$REPO/.env" | cut -d= -f2)
    [[ -n $(chat 18001 "$coder") ]] || die "the coder ($coder) did not answer on 127.0.0.1:18001"
    ok "coder answers"
    [[ -n $(chat 18005 "$vision") ]] || die "the vision model ($vision) did not answer on 127.0.0.1:18005"
    ok "vision answers"
    docker exec vllm-guard curl -sf -m 5 http://localhost:8006/health >/dev/null || die "the charter guard does not answer"
    ok "charter guard answers"
    curl -sf -m 5 http://127.0.0.1:18002/health >/dev/null || die "vllm-proxy does not answer on 127.0.0.1:18002"
    ok "vllm-proxy answers"
    curl -sf -m 5 http://127.0.0.1:8500/health >/dev/null || die "pearl does not answer on 127.0.0.1:8500"
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 http://127.0.0.1:8500/v1/chat/completions \
        -H 'Content-Type: application/json' -d '{"messages":[]}')
    [[ $code == 401 ]] || die "pearl answered $code to a request without a token; it must refuse it (401)"
    ok "pearl answers, and refuses requests without a token"
    curl -sf -m 5 http://127.0.0.1:19000/health >/dev/null || die "the agent memory (hybrid-memory-proxy) does not answer"
    ok "agent memory answers"
    systemctl is-active --quiet fvllmp-fed-tasks || die "the task runner is not running (journalctl -u fvllmp-fed-tasks)"
    ok "task runner running"
fi

cat <<EOF

${CG}FVLLMP is installed on this node: $NAME ($HOST).${C0}

  Dashboard:                                    http://$HOST:9200/
  Owner page (owner key, charter, partners, relay):  https://$HOST:9240/
  Tasks page (tasks, applications, peers):    http://$HOST:9230/owner/
  Gate login: user and password in $REPO/.env (UI_GATE_USER, UI_GATE_PASSWORD)
  Models for the lab's own programs, through pearl (port 8500), a token each:
    sudo -u fvllmp $REPO/maintenance/pearl_token.sh add <name> <project path>
  This node's certificate, for joining:        $REPO/vllm_proxy_otp/federation/tls/node.crt
  Install log:                                  $LOG

Next: join the federation with another node's owner (docs/JOINING.md):
  1. your owner key:      sudo -u fvllmp $REPO/maintenance/owner.sh init "<your name>"
  2. accept the charter:  sudo -u fvllmp $REPO/maintenance/federation.sh charter accept
     (or the Owner page; once per version, oldest first, until it says "already accepted")
     then:                sudo -u fvllmp $REPO/maintenance/federation.sh charter mode enforce
  3. then, with the other owner:  maintenance/join.sh card | accept | finish
Until then this node runs on its own and takes no work from anyone.
EOF
