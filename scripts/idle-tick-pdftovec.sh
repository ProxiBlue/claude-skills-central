#!/usr/bin/env bash
# Host cron entry for the pdftovec idle tick (host-tickets #13):
#   17 * * * * .../cron-guard.sh pdftovec-idle-tick .../idle-tick-pdftovec.sh >> /tmp/pdftovec-idle-tick.log 2>&1
# The web container has no cron daemon, so the host runs the gate inside it. Container down (ddev stopped or
# restarting) = a quiet skip, not an alert. Gate exit: 0 skip or wake ok, 2 a check failed, else claude's status.
# Two ticks (ticket flow, pdftovec #356, owner 2026-12-26):
#   1. plan tick: tickets labelled ready-to-plan get a plan and move to ready-to-focus. Own lock, changes no file,
#      so it runs even while a build from an earlier hour is still going.
#   2. build tick: one ready-to-code ticket is built, as before. Never a ticket in the plan or focus stage.
set -uo pipefail
C=ddev-pdftovec-web
if [ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" != "true" ]; then
  echo "[$(date -Is)] SKIP: container $C not running"
  exit 0
fi
GATE='python3 .claude/scripts/idle-tick-precheck.py --repo ProxiBlue/pdftovec --skip-issue 69 --exclude-label needs-owner --repo-path /var/www/html'
docker exec -u 1000 -w /var/www/html "$C" bash -lc \
  "$GATE --plan-label ready-to-plan --plan-only -- .claude/scripts/idle-tick-wake.sh"
plan_rc=$?
docker exec -u 1000 -w /var/www/html "$C" bash -lc "$GATE -- .claude/scripts/idle-tick-wake.sh"
build_rc=$?
[ "$build_rc" -ne 0 ] && exit "$build_rc"
exit "$plan_rc"
