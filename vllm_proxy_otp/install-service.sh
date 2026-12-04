#!/usr/bin/env bash
# install-service.sh — installs vllm-proxy-otp.service with all paths
# substituted from the ACTUAL environment, never hardcoded.
set -euo pipefail
cd "$(dirname "$0")"
REPO_DIR="$(pwd)"
BIN="${REPO_DIR}/_build/default/rel/vllm_proxy/bin/vllm_proxy"

echo "Installing systemd unit for vllm_proxy_otp"
echo "  Repo directory: ${REPO_DIR}"

if [ ! -f vllm-proxy-otp.service ]; then
    echo "ERROR: vllm-proxy-otp.service not found in ${REPO_DIR}" >&2
    exit 1
fi

# Catch the most common cause of 203/EXEC and 1/FAILURE before installing:
if [ ! -e "$BIN" ]; then
    echo ""
    echo "ERROR: release binary not found at:"
    echo "  ${BIN}"
    echo ""
    echo "Run 'rebar3 release' first, then re-run this script."
    exit 1
fi
if [ ! -x "$BIN" ]; then
    echo "ERROR: release binary exists but is not executable: ${BIN}"
    echo "Run: chmod +x ${BIN}"
    exit 1
fi
echo "  Release binary: OK"

# Locate the vllm binary so the systemd unit's PATH includes it.
# systemd's default PATH doesn't include ~/.local/bin where pip-installed
# tools typically live, which would cause vllm_proc to fail to start vLLM
# even though `which vllm` works fine in a normal login shell.
VLLM_BINARY="$(which vllm 2>/dev/null || true)"
if [ -z "$VLLM_BINARY" ]; then
    # Try common non-PATH locations as a fallback
    for CANDIDATE in \
        "$HOME/.local/bin/vllm" \
        "/usr/local/bin/vllm" \
        "/opt/vllm/bin/vllm"; do
        if [ -x "$CANDIDATE" ]; then
            VLLM_BINARY="$CANDIDATE"
            break
        fi
    done
fi

if [ -z "$VLLM_BINARY" ]; then
    echo ""
    echo "WARNING: could not find the vllm binary on PATH or in common locations."
    echo "  The systemd unit will use __VLLM_BIN_DIR__=/usr/local/bin as a fallback."
    echo "  If vllm_managed=true in sys.config (the default), set vllm_bin explicitly:"
    echo "    {vllm_bin, \"/absolute/path/to/vllm\"}"
    echo "  Or set vllm_managed=false to manage vLLM externally."
    VLLM_BIN_DIR="/usr/local/bin"
else
    VLLM_BIN_DIR="$(dirname "$VLLM_BINARY")"
    echo "  vllm binary:   ${VLLM_BINARY}"
    echo "  Will add to PATH: ${VLLM_BIN_DIR}"
fi

TMP_UNIT="$(mktemp)"
sed \
    -e "s#__VLLM_PROXY_DIR__#${REPO_DIR}#g" \
    -e "s#__VLLM_PROXY_USER__#$(id -un)#g" \
    -e "s#__VLLM_BIN_DIR__#${VLLM_BIN_DIR}#g" \
    vllm-proxy-otp.service > "$TMP_UNIT"

echo ""
echo "Installing to /etc/systemd/system/vllm-proxy-otp.service (sudo)..."
sudo cp "$TMP_UNIT" /etc/systemd/system/vllm-proxy-otp.service
rm -f "$TMP_UNIT"
sudo systemctl daemon-reload

echo ""
echo "Done. Sanity-check the substituted paths:"
echo "  systemctl cat vllm-proxy-otp | grep -E 'Exec|Working|PATH|Config'"
echo ""
echo "Then start it:"
echo "  sudo systemctl enable --now vllm-proxy-otp"
echo "  journalctl -u vllm-proxy-otp -f"
