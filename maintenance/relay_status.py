#!/usr/bin/env python3
"""This DGX's relay settings and what its proxy sees, as JSON, for the
owner's dashboard (owner_agent_otp, Step 6) and `federation.sh relay show`.

    maintenance/relay_status.py

consent: the owner's signed consent (without the signature), or null;
shares: {model: slots} from local.config (federation.sh relay share);
blocked: the DGXs blocked for relay; models: the models this DGX serves;
proxy: the "relay" block of vllm-proxy's /federation (null if it does not
answer). FVLLMP_PROXY_URL: vllm-proxy (http://127.0.0.1:18002).
"""
import glob
import json
import os
import re
import sys
import urllib.request

FED = "vllm_proxy_otp/federation"


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def get(url):
    try:
        with urllib.request.urlopen(url, timeout=5) as r:
            return json.load(r)
    except Exception:  # noqa: BLE001 - the proxy may be down; the page says so
        return None


consent = read_json(os.path.join(FED, "relay", "consent.json"))
listing = read_json(os.path.join(FED, "relay", "listing.json"))
if listing:
    listing.pop("owner_sig", None)
if consent:
    consent.pop("owner_sig", None)
shares = {}
try:
    for line in open(os.path.join(FED, "local.config"), encoding="utf-8"):
        m = re.match(r'\{federation_relay_share, #\{<<"([^"]+)">> => (\d+)\}\}\.', line)
        if m:
            shares[m.group(1)] = int(m.group(2))
except OSError:
    pass
try:
    blocked = [n for n in open(os.path.join(FED, "relay", "blocked"), encoding="utf-8").read().split() if n]
except OSError:
    blocked = []
proxy = os.environ.get("FVLLMP_PROXY_URL", "http://127.0.0.1:18002")
sched = get(proxy + "/scheduler") or {}
models = sorted(m for m, h in (sched.get("model_health") or {}).items() if not (h or {}).get("alias_of"))
# Tasks travel as the service "fed-tasks" (docs/RELAY-DESIGN.md §12), on a
# node with the task runner (its gate key is installed).
if glob.glob("ui_gate/fed-tasks-key*.inc"):
    models.append("fed-tasks")
fed = get(proxy + "/federation")
json.dump({"consent": consent, "listing": listing, "shares": shares, "blocked": blocked, "models": models,
           "proxy": (fed or {}).get("relay") if fed else None}, sys.stdout)
print()
