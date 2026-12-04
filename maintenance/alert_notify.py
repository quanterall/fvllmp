#!/usr/bin/env python3
"""Tell the owner about alerts: email and ntfy (docs/FEDERATION.md, "Alerts
between DGXs"). Run every minute by fvllmp-alert-notify.timer, as fvllmp.

The DGXs pass alerts to each other (vllm_federation_alerts); this sends
each incident of this DGX's inbox to its owner once when it opens and once
when it is resolved:
  - email from ALERT_EMAIL_FROM to ALERT_EMAIL_TO, through a mail server
    on this host (submission on 127.0.0.1:587, the mailbox's password in
    ALERT_SMTP_PASSWORD);
  - ntfy on this DGX (127.0.0.1:2586, topic fvllmp-alerts, NTFY_TOKEN from
    maintenance/ntfy_setup.sh).
A channel without its setting is skipped; one that fails is tried again on
the next run (each channel keeps its own record of what it sent).

It also notices a reboot of this DGX (the kernel's boot id changed) and
raises it as an alert about this DGX, which its partners then see too;
resolved 30 minutes later.

State: ~/.local/state/fvllmp/alert_notify.json. No outside service.
"""
import json
import os
import smtplib
import socket
import ssl
import sys
import time
import urllib.request
from email.message import EmailMessage

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATE = os.path.expanduser("~/.local/state/fvllmp/alert_notify.json")
PROXY = "http://127.0.0.1:18002"
NTFY = "http://127.0.0.1:2586"
TOPIC = "fvllmp-alerts"
REBOOT_OPEN_S = 1800
HOST = socket.gethostname()


def env():
    vals = {}
    try:
        with open(os.path.join(REPO, ".env")) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    vals[k] = v
    except OSError:
        pass
    return vals


def http(method, url, body=None, headers=None, timeout=10):
    req = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def log(msg):
    print(msg, flush=True)


# ── Channels ────────────────────────────────────────────────────────────────

def subject(inc, state):
    head = "resolved" if state == "resolved" else inc.get("severity", "warning")
    return f"[{head}] {inc.get('about')}: {inc.get('text')}"


def body(inc, state):
    t = lambda s: time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(s)) if s else "?"
    return "\n".join([
        f"{'RESOLVED' if state == 'resolved' else 'OPEN'}: {inc.get('text')}",
        "",
        f"About:     {inc.get('about')}",
        f"Type:      {inc.get('type')}",
        f"Severity:  {inc.get('severity')}",
        f"Since:     {t(inc.get('since'))}",
        f"Seen by:   {', '.join(inc.get('observers') or [])}",
        f"Updated:   {t(inc.get('updated'))}",
        "",
        f"Sent by {HOST}. All alerts: dashboard :9200, Overview -> Alerts.",
    ])


def send_email(cfg, inc, state):
    pw = cfg.get("ALERT_SMTP_PASSWORD")
    if not pw:
        return None                                   # channel not set up
    sender = cfg.get("ALERT_EMAIL_FROM")
    if not sender:
        return None                                   # no sender address set
    to = [a.strip() for a in cfg.get("ALERT_EMAIL_TO", sender).split(",") if a.strip()]
    host = cfg.get("ALERT_SMTP_HOST", "127.0.0.1")
    port = int(cfg.get("ALERT_SMTP_PORT", "587"))
    msg = EmailMessage()
    msg["From"], msg["To"] = sender, ", ".join(to)
    msg["Subject"] = subject(inc, state)
    msg.set_content(body(inc, state))
    ctx = ssl.create_default_context()
    if host in ("127.0.0.1", "localhost", "::1"):
        # The mail server on this host, over loopback: its certificate names
        # the public mail host, not 127.0.0.1. The connection never leaves it.
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    with smtplib.SMTP(host, port, timeout=20) as s:
        s.starttls(context=ctx)
        s.login(sender, pw)
        s.send_message(msg)
    return True


def send_ntfy(cfg, inc, state):
    tok = cfg.get("NTFY_TOKEN")
    if not tok:
        return None
    prio = {"critical": "5", "warning": "4", "info": "3"}.get(inc.get("severity"), "3")
    if state == "resolved":
        prio, tags = "2", "white_check_mark"
    else:
        tags = {"critical": "rotating_light", "warning": "warning"}.get(inc.get("severity"), "information_source")
    http("POST", f"{NTFY}/{TOPIC}", body(inc, state).encode(), {
        "Authorization": f"Bearer {tok}",
        "Title": subject(inc, state).encode("ascii", "replace").decode(),
        "Priority": prio, "Tags": tags})
    return True


CHANNELS = {"email": send_email, "ntfy": send_ntfy}


# ── Main ────────────────────────────────────────────────────────────────────

def load_state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(st):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".new"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, STATE)


def post_local(event):
    http("POST", f"{PROXY}/alerts/local", json.dumps(event).encode(), {"content-type": "application/json"})


def check_reboot(st):
    try:
        with open("/proc/sys/kernel/random/boot_id") as f:
            boot = f.read().strip()
    except OSError:
        return
    now = int(time.time())
    prev = st.get("boot_id")
    if prev and prev != boot:
        up = time.strftime("%Y-%m-%d %H:%M", time.localtime(now - int(float(open("/proc/uptime").read().split()[0]))))
        post_local({"type": "reboot", "severity": "warning", "key": "reboot",
                    "text": f"{HOST} restarted (up since {up})"})
        st["reboot_open_at"] = now
        log(f"reboot noticed: {prev[:8]} -> {boot[:8]}")
    st["boot_id"] = boot
    if st.get("reboot_open_at") and now - st["reboot_open_at"] >= REBOOT_OPEN_S:
        post_local({"type": "reboot", "severity": "warning", "key": "reboot", "state": "resolved",
                    "text": f"{HOST} restarted"})
        st.pop("reboot_open_at", None)


def main():
    cfg = env()
    st = load_state()
    try:
        check_reboot(st)
    except Exception as e:                                   # the proxy may still be starting
        log(f"reboot check: {e}")
    try:
        data = json.loads(http("GET", f"{PROXY}/federation/alerts"))
    except Exception as e:
        log(f"vllm-proxy did not answer: {e}")
        save_state(st)
        return 1
    sent = st.setdefault("sent", {})
    for inc in data.get("incidents", []):
        key, state = inc.get("key"), inc.get("state")
        rec = sent.setdefault(key, {})
        for name, fn in CHANNELS.items():
            done = rec.get(name)
            # Open: once. Resolved: once, and only after its opening was sent
            # (an incident that opened and closed before we looked stays quiet).
            due = (state == "open" and done != "open") or (state == "resolved" and done == "open")
            if not due:
                if state == "resolved" and done is None:
                    rec[name] = "resolved"
                continue
            try:
                r = fn(cfg, inc, state)
                if r:
                    rec[name] = state
                    log(f"{name}: {state} {key}")
            except Exception as e:
                log(f"{name}: could not send {key} ({e}); next run tries again")
    # Forget keys the inbox no longer has.
    live = {i.get("key") for i in data.get("incidents", [])}
    st["sent"] = {k: v for k, v in sent.items() if k in live}
    save_state(st)
    return 0


if __name__ == "__main__":
    sys.exit(main())
