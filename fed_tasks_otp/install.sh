#!/usr/bin/env bash
# Install the federation task runner on this node (docs/TASKS-DESIGN.md,
# fed_tasks_otp/README.md). Run with sudo, once per node; running it again
# is safe: it upgrades the release and keeps the user, data and policy.
#
#   sudo bash install.sh <release.tar.gz> <unit file> <node name> [FVLLMP checkout]
#   e.g. sudo bash install.sh fed_tasks-0.1.0.tar.gz fvllmp-fed-tasks.service dgx-b /home/fvllmp/dgx-spark
#
# What it does:
#   - the user fed-tasks (home /srv/fed-tasks, no login shell), a
#     subordinate ID range after every existing one, and linger;
#   - that user's own rootless Docker (needs docker-ce-rootless-extras and
#     uidmap installed);
#   - the release in /srv/fed-tasks/rel, its environment and config;
#   - the systemd unit, enabled and started.
# It writes no task policy: without /srv/fed-tasks/policy.json the node takes
# no tasks.
set -euo pipefail
TAR=${1:?usage: install.sh <release.tar.gz> <unit file> <node name>}
UNIT=${2:?usage: install.sh <release.tar.gz> <unit file> <node name>}
NODE=${3:?usage: install.sh <release.tar.gz> <unit file> <node name>}
REPO=${4:-/home/fvllmp/dgx-spark}
[[ -d $REPO/ui_gate && -d $REPO/vllm_proxy_otp/federation ]] || { echo "$REPO is not the FVLLMP checkout" >&2; exit 1; }
U=fed-tasks
H=/srv/fed-tasks
[[ $EUID -eq 0 ]] || { echo "run it with sudo" >&2; exit 1; }
command -v dockerd-rootless-setuptool.sh >/dev/null && command -v newuidmap >/dev/null \
    || { echo "first: apt-get install docker-ce-rootless-extras uidmap" >&2; exit 1; }
[[ $NODE =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "node name: lowercase letters, digits, . _ -" >&2; exit 1; }

if ! id "$U" >/dev/null 2>&1; then
    useradd --system --create-home --home-dir "$H" --shell /usr/sbin/nologin --user-group "$U"
    echo "fed-tasks: user created"
fi
chmod 750 "$H"
uid=$(id -u "$U")

# One range after every existing one, the same in both files.
if ! grep -q "^$U:" /etc/subuid || ! grep -q "^$U:" /etc/subgid; then
    start=$(cat /etc/subuid /etc/subgid | awk -F: '{e=$2+$3; if (e>m) m=e} END {print (m<100000 ? 100000 : m)}')
    grep -q "^$U:" /etc/subuid || echo "$U:$start:65536" >> /etc/subuid
    grep -q "^$U:" /etc/subgid || echo "$U:$start:65536" >> /etc/subgid
    echo "fed-tasks: subordinate IDs $start-$((start + 65535))"
fi

loginctl enable-linger "$U"
for _ in $(seq 1 40); do [[ -S /run/user/$uid/bus ]] && break; sleep 0.25; done
[[ -S /run/user/$uid/bus ]] || { echo "the user's systemd did not start (/run/user/$uid/bus)" >&2; exit 1; }
RUN=(sudo -u "$U" env "XDG_RUNTIME_DIR=/run/user/$uid" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" "HOME=$H")
if ! "${RUN[@]}" systemctl --user is-active --quiet docker; then
    "${RUN[@]}" bash -c 'cd ~ && dockerd-rootless-setuptool.sh install' | tail -3
fi
"${RUN[@]}" systemctl --user enable --now docker >/dev/null 2>&1 || true
"${RUN[@]}" env "DOCKER_HOST=unix:///run/user/$uid/docker.sock" docker info --format 'fed-tasks: rootless Docker {{.ServerVersion}} ({{range .SecurityOptions}}{{.}} {{end}})'

# The release, replaced whole; state and policy stay.
systemctl stop fvllmp-fed-tasks 2>/dev/null || true
rm -rf "$H/rel.new"
install -d -o "$U" -g "$U" -m 750 "$H/rel.new" "$H/state" "$H/rel-tmp"
tar -xzf "$TAR" -C "$H/rel.new"
chown -R "$U:$U" "$H/rel.new"
rm -rf "$H/rel"
mv "$H/rel.new" "$H/rel"

cat > "$H/sys.config" <<EOF
%% Written by install.sh; the release's defaults plus this node's name.
[{fed_tasks, [{listen_ip, {127,0,0,1}}, {port, 18100},
              {state_dir, "$H/state"}, {policy_file, "$H/policy.json"},
              {docker, ["docker"]}, {node_name, "$NODE"},
              {log_cut, 16000}, {body_limit, 4194304}]},
 {kernel, [{logger_level, notice}]}].
EOF
# The Erlang node's distribution: loopback only, and a cookie of this node's
# own (kept across reinstalls). Only the start script uses it (stop, ping).
[[ -s $H/cookie ]] || ( umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$H/cookie" )
cat > "$H/vm.args" <<EOF
-sname fed_tasks
-setcookie $(cat "$H/cookie")
-kernel inet_dist_use_interface {127,0,0,1}
+K true
+A 8
EOF
cat > "$H/env" <<EOF
XDG_RUNTIME_DIR=/run/user/$uid
DOCKER_HOST=unix:///run/user/$uid/docker.sock
RELX_CONFIG_PATH=$H/sys.config
VMARGS_PATH=$H/vm.args
RELX_OUT_FILE_PATH=$H/rel-tmp
ERL_EPMD_ADDRESS=127.0.0.1
EOF
chown "$U:$U" "$H/sys.config" "$H/env" "$H/vm.args" "$H/cookie"
chmod 600 "$H/vm.args" "$H/cookie"
chmod 640 "$H/sys.config"
chmod 600 "$H/env"

# The node's task key (kept across reinstalls): the runner holds it; the gate
# adds it to what it passes to the runner (fed-tasks-key.inc), so the runner
# can trust "this is a peer" and "this is the owner"; the proxy keeps only its
# SHA-256, to know the runner when it forwards tasks to peers.
[[ -s $H/node-key ]] || ( umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$H/node-key" )
chown "$U:$U" "$H/node-key"
chmod 600 "$H/node-key"
owner=$(stat -c %U "$REPO")
( umask 077; printf 'proxy_set_header X-Fed-Tasks-Key "%s";\n' "$(cat "$H/node-key")" > "$REPO/ui_gate/fed-tasks-key.inc" )
chown "$owner:$owner" "$REPO/ui_gate/fed-tasks-key.inc"
printf '%s\n' "$(tr -d '\n' < "$H/node-key" | sha256sum | cut -d' ' -f1)" > "$REPO/vllm_proxy_otp/federation/fed-tasks.key"
chown "$owner:$owner" "$REPO/vllm_proxy_otp/federation/fed-tasks.key"
chmod 644 "$REPO/vllm_proxy_otp/federation/fed-tasks.key"
if docker ps --format '{{.Names}}' | grep -qx ui-gate; then
    docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -t -q && docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -s reload
fi

install -m 644 "$UNIT" /etc/systemd/system/fvllmp-fed-tasks.service
systemctl daemon-reload
systemctl enable --now fvllmp-fed-tasks
# service-info answers identified callers only: ask as the owner, with the
# node's task key. The release takes a few seconds to start.
info() { curl -s -m 2 -H "x-fed-tasks-key: $(cat "$H/node-key")" -H "x-fed-owner: 1" \
              http://127.0.0.1:18100/ga4gh/tes/v1/service-info; }
for _ in $(seq 1 120); do
    info | grep -q '"fvllmp"' && break
    sleep 0.5
done
info | grep -o '"node":"[^"]*"' \
    || { echo "fed-tasks did not answer in 60 s; journalctl -u fvllmp-fed-tasks" >&2; exit 1; }
echo
echo "fed-tasks: installed and running. The owner's page: the dashboard's Tasks tab (gate :9230)."
echo "fed-tasks: it takes no tasks until the owner allows applications or peers there."
