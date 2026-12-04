#!/usr/bin/env bash
# Install the owner agent on this node (docs/OWNER-KEY.md): the dashboard's
# Owner tab, through the gate's :9240, operator login only. Run with sudo;
# running it again upgrades the release and keeps the keys.
#
#   sudo bash owner_agent_otp/install.sh <release.tar.gz> [FVLLMP checkout, default /home/fvllmp/dgx-spark]
#
# It runs as fvllmp (it carries out the owner's acts with the repository's
# scripts), on 127.0.0.1:18300. It holds no secret of the owner: the owner
# key stays encrypted with the owner's passphrase, opened only in the owner's
# browser. Its own key (~fvllmp/.config/fvllmp/owner-agent.key) only proves
# that a request came through the gate.
set -euo pipefail
TAR=${1:?usage: install.sh <release.tar.gz> [checkout]}
REPO=${2:-/home/fvllmp/dgx-spark}
U=fvllmp
H=/home/$U/.local/share/fvllmp/owner-agent
CFG=/home/$U/.config/fvllmp
[[ $EUID -eq 0 ]] || { echo "run it with sudo" >&2; exit 1; }
[[ -d $REPO/ui_gate && -f $REPO/maintenance/owner.sh ]] || { echo "$REPO is not the FVLLMP checkout (with owner.sh)" >&2; exit 1; }
RUN=(runuser -u "$U" --)

systemctl stop fvllmp-owner-agent 2>/dev/null || true
"${RUN[@]}" mkdir -p "$H" "$CFG"; chmod 700 "$CFG"
rm -rf "$H/rel.new"; "${RUN[@]}" mkdir -p "$H/rel.new" "$H/tmp"
"${RUN[@]}" tar -xzf "$TAR" -C "$H/rel.new"
rm -rf "$H/rel"; mv "$H/rel.new" "$H/rel"

"${RUN[@]}" tee "$H/sys.config" >/dev/null <<CONF
%% Written by owner_agent_otp/install.sh.
[{owner_agent, [{listen_ip, {127,0,0,1}}, {port, 18300},
                {repo, "$REPO"}, {releases_dir, "/home/$U/fvllmp-releases"},
                {owner_key, "$CFG/owner.key"}, {key_file, "$CFG/owner-agent.key"}]},
 {kernel, [{logger_level, notice}]}].
CONF
[[ -s $H/cookie ]] || "${RUN[@]}" bash -c "umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > '$H/cookie'"
"${RUN[@]}" tee "$H/vm.args" >/dev/null <<ARGS
-sname owner_agent
-setcookie $(cat "$H/cookie")
-kernel inet_dist_use_interface {127,0,0,1}
ARGS
"${RUN[@]}" tee "$H/env" >/dev/null <<ENVF
RELX_CONFIG_PATH=$H/sys.config
VMARGS_PATH=$H/vm.args
RELX_OUT_FILE_PATH=$H/tmp
ERL_EPMD_ADDRESS=127.0.0.1
ENVF
chmod 600 "$H/vm.args" "$H/cookie" "$H/env"

# The agent's key: the gate adds it to what it passes on (owner-agent-key.inc,
# read by the gate's nginx master only); without it the agent refuses.
[[ -s $CFG/owner-agent.key ]] || "${RUN[@]}" bash -c "umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > '$CFG/owner-agent.key'"
( umask 077; printf 'proxy_set_header X-Owner-Agent-Key "%s";\n' "$(cat "$CFG/owner-agent.key")" > "$REPO/ui_gate/owner-agent-key.inc" )
chown "$U:$U" "$REPO/ui_gate/owner-agent-key.inc"

install -m 644 "$REPO/owner_agent_otp/fvllmp-owner-agent.service" /etc/systemd/system/fvllmp-owner-agent.service
systemctl daemon-reload
systemctl enable --now fvllmp-owner-agent >/dev/null

if docker ps --format '{{.Names}}' | grep -qx ui-gate; then
    docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -t -q && docker exec ui-gate nginx -c /etc/nginx/gate/nginx.conf -s reload
fi
for _ in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 2 -H "X-Owner-Agent-Key: $(cat "$CFG/owner-agent.key")" http://127.0.0.1:18300/api/state || true)
    [[ $code == 200 ]] && break; sleep 1
done
[[ ${code:-} == 200 ]] || { echo "owner-agent: not answering (journalctl -u fvllmp-owner-agent)" >&2; exit 1; }
echo "owner-agent: installed and running. The owner's page: the dashboard's Owner tab (gate :9240)."
