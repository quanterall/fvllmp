#!/usr/bin/env bash
# pearl client tokens (pearl_erl/src/pearl_auth.erl).
#
#   maintenance/pearl_token.sh add <name> <any | none | /cwd/path[,/cwd/path]> [--admin | --observer] [--route-only]
#       /root/* in the list: every direct child /root/<name>, each its own
#       project (a service hosting many agents, e.g. eagent's instances)
#       --observer: may read /stats and /routing/recent, nothing else (with scope none, no chat)
#       --route-only: pearl routes its requests but neither injects nor stores memory
#           (a client with its own memory, e.g. eagent)
#       prints the new token once, alone on stdout; only its SHA-256 is kept
#   maintenance/pearl_token.sh revoke <name>
#   maintenance/pearl_token.sh scope <name> <scope>
#       the same token (its secret unchanged), other projects: a team that moved
#   maintenance/pearl_token.sh mode <off | warn | enforce>
#   maintenance/pearl_token.sh list
#   maintenance/pearl_token.sh init
#       first deploy: creates the file (mode enforce) and an admin token,
#       saved in .env as PEARL_ADMIN_TOKEN (the dashboard and tests use it)
#
# The file is pearl_erl/auth/tokens.config (gitignored, one entry per line).
# Every change is checked with erl before it replaces the file, then pearl
# re-reads it (POST /admin/reload with PEARL_ADMIN_TOKEN, else docker exec).
set -euo pipefail
cd "$(dirname "$0")/.."

DIR=pearl_erl/auth
FILE=$DIR/tokens.config
PEARL=${PEARL_URL:-http://127.0.0.1:8500}

die() { echo "pearl_token: $*" >&2; exit 1; }
get_env() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1; }
set_env() {
    touch .env
    chmod 600 .env
    if grep -q "^$1=" .env; then sed -i "s#^$1=.*#$1=$2#" .env; else echo "$1=$2" >> .env; fi
}

# parses <file>: erl, else the erlang image the pearl build already uses
parses() {
    local expr="case file:consult(\"%s\") of {ok, _} -> halt(0); E -> io:format(\"~p~n\", [E]), halt(1) end."
    if command -v erl >/dev/null 2>&1; then
        erl -noshell -eval "$(printf "$expr" "$1")"
    else
        docker run --rm -v "$PWD/$DIR:/check:ro" erlang:26-alpine \
            erl -noshell -eval "$(printf "$expr" "/check/$(basename "$1")")"
    fi
}

# replace_file <new contents file>: check, install, reload
replace_file() {
    parses "$1" || { rm -f "$1"; die "the new file does not parse; nothing changed"; }
    chmod 644 "$1"   # read by the pearl user inside the container
    mv "$1" "$FILE"
    reload
}

reload() {
    local tok out
    tok=$(get_env PEARL_ADMIN_TOKEN || true)
    # The header goes through stdin, not argv, where other users' ps could see it.
    if out=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" |
             curl -sf -m 10 -K - -X POST "$PEARL/admin/reload" 2>/dev/null); then
        echo "pearl reloaded: $out" >&2
    elif docker exec pearl-erl /app/bin/pearl_erl eval 'pearl_auth:load().' >/dev/null 2>&1; then
        echo "pearl reloaded (docker exec)" >&2
    else
        echo "pearl is not running; it reads $FILE when it starts" >&2
    fi
}

# projects_term <any | none | /cwd/path[,/cwd/path] | /root/*[,...]>: the Erlang term
projects_term() {
    local scope=$1 projects p
    if [[ $scope == any ]]; then
        projects=any
    elif [[ $scope == none ]]; then
        projects="[]"
    else
        projects="["
        IFS=',' read -ra paths <<< "$scope"
        for p in "${paths[@]}"; do
            if [[ $p == */\* ]]; then
                p=${p%/\*}
                [[ $p =~ ^/[A-Za-z0-9/._-]+$ ]] || die "not an absolute path: $p/*"
                projects+="{children_of, <<\"$p\">>},"
                continue
            fi
            [[ $p =~ ^/[A-Za-z0-9/._-]*$ ]] || die "not an absolute path: $p"
            projects+="<<\"$p\">>,"
        done
        projects="${projects%,}]"
    fi
    printf '%s' "$projects"
}

add() {
    local name=$1 scope=$2 admin=${3:-} routeonly=${4:-} projects token hash memory=""
    if [[ $admin == --route-only ]]; then admin=$routeonly; routeonly=--route-only; fi
    [[ -z $routeonly || $routeonly == --route-only ]] || die "unknown option: $routeonly"
    [[ $routeonly == --route-only ]] && memory=", memory => false"
    [[ $name =~ ^[a-z0-9][a-z0-9._-]{0,40}$ ]] || die "name: lowercase letters, digits, . _ -"
    [[ -f $FILE ]] || die "no $FILE: run '$0 init' first"
    ! grep -q "name => <<\"$name\">>" "$FILE" || die "a token named $name exists; revoke it first"
    [[ -z $admin || $admin == --admin || $admin == --observer ]] || die "the last argument is --admin or --observer"
    projects=$(projects_term "$scope")
    token="fvl_$(openssl rand -hex 24)"
    hash=$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)
    cp "$FILE" "$FILE.new"
    #% observe => true: may read /stats and /routing/recent (pearl_auth), for a
    #% monitor in another layer that must not hold the admin token.
    printf '{token, #{name => <<"%s">>, sha256 => <<"%s">>, projects => %s, admin => %s, observe => %s%s, created => <<"%s">>}}.\n' \
        "$name" "$hash" "$projects" "$([[ $admin == --admin ]] && echo true || echo false)" \
        "$([[ $admin == --observer ]] && echo true || echo false)" "$memory" \
        "$(date -u +%FT%TZ)" >> "$FILE.new"
    replace_file "$FILE.new"
    echo "$token"
}

# scope <name> <scope>: the token keeps its secret; only its projects change
scope() {
    grep -q "name => <<\"$1\">>" "$FILE" || die "no token named $1"
    local projects
    projects=$(projects_term "$2")
    NAME=$1 PROJECTS=$projects python3 - "$FILE" "$FILE.new" <<'PY'
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
name, projects = os.environ["NAME"], os.environ["PROJECTS"]
out, n = [], 0
for line in open(src):
    if line.startswith('{token, #{name => <<"%s">>,' % name):
        line, k = re.subn(r"projects => .*?, admin => ", "projects => %s, admin => " % projects.replace("\\", "\\\\"), line, count=1)
        n += k
    out.append(line)
if n != 1:
    sys.exit("pearl_token: could not find the projects of %s" % name)
open(dst, "w").writelines(out)
PY
    replace_file "$FILE.new"
    echo "scoped $1 to $projects" >&2
}

revoke() {
    grep -q "name => <<\"$1\">>" "$FILE" || die "no token named $1"
    grep -v "name => <<\"$1\">>" "$FILE" > "$FILE.new" || true
    replace_file "$FILE.new"
    echo "revoked $1" >&2
}

mode() {
    [[ $1 =~ ^(off|warn|enforce)$ ]] || die "mode: off, warn or enforce"
    sed "s/^{mode, [a-z]*}\./{mode, $1}./" "$FILE" > "$FILE.new"
    grep -q "^{mode, $1}\.$" "$FILE.new" || { rm -f "$FILE.new"; die "no {mode, _}. line in $FILE"; }
    replace_file "$FILE.new"
}

list() {
    sed -n 's/^{mode, \([a-z]*\)}\./mode: \1/p' "$FILE"
    sed -n 's/^{token, #{name => <<"\([^"]*\)">>, sha256 => <<"[0-9a-f]*">>, projects => \(.*\), admin => \([a-z]*\)\(, observe => [a-z]*\)\{0,1\}\(, memory => [a-z]*\)\{0,1\}, created => <<"\([^"]*\)">>}}\./\1  admin=\3\4\5  created=\6  projects=\2/p' "$FILE"
}

init() {
    if [[ -f $FILE ]]; then
        echo "$FILE exists; leaving it" >&2
        return
    fi
    mkdir -p "$DIR"
    chmod 755 "$DIR"
    printf '%s\n' \
        '%% pearl client tokens: SHA-256 hashes only. See pearl_erl/src/pearl_auth.erl;' \
        '%% managed by maintenance/pearl_token.sh.' \
        '{mode, enforce}.' > "$FILE"
    chmod 644 "$FILE"
    set_env PEARL_ADMIN_TOKEN "$(add fvllmp-admin any --admin)"
    echo "created $FILE (mode enforce) and an admin token, saved in .env as PEARL_ADMIN_TOKEN" >&2
}

case "${1:-}" in
    add)    [[ $# -ge 3 ]] || die "usage: add <name> <any|/cwd/path[,...]|/root/*> [--admin|--observer] [--route-only]"; add "$2" "$3" "${4:-}" "${5:-}" ;;
    revoke) [[ $# -eq 2 ]] || die "usage: revoke <name>"; revoke "$2" ;;
    scope)  [[ $# -eq 3 ]] || die "usage: scope <name> <any|none|/cwd/path[,...]|/root/*>"; scope "$2" "$3" ;;
    mode)   [[ $# -eq 2 ]] || die "usage: mode <off|warn|enforce>"; mode "$2" ;;
    list)   list ;;
    init)   init ;;
    *)      sed -n '2,21p' "$0"; exit 1 ;;
esac
