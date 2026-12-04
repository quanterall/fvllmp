#!/bin/sh
# Start the login gate (ui-gate) if it is not running. Run every 2 minutes by
# fvllmp-ui-gate-watchdog.timer.
#
# Why: after the host restart of 2026-10-14 every FVLLMP container came back
# except ui-gate (network_mode: host, restart=unless-stopped) — it stayed
# Exited for two hours with nothing but "stale sandbox" warnings in dockerd's
# journal, and every dashboard port (9200, 9300-9302, 9310) was closed.
#
# To stop the gate on purpose:  touch /run/fvllmp-ui-gate.hold
# (cleared at the next reboot, or rm it).
set -eu
[ -e /run/fvllmp-ui-gate.hold ] && exit 0
state=$(docker inspect -f '{{.State.Running}}' ui-gate 2>/dev/null || echo missing)
case "$state" in
    true) exit 0 ;;
    missing) echo "ui-gate-watchdog: no ui-gate container; not creating one (docker compose up -d --no-deps ui-gate)" >&2; exit 1 ;;
    *) echo "ui-gate-watchdog: ui-gate was not running; starting it" >&2
       exec docker start ui-gate ;;
esac
