#!/usr/bin/env bash
# Host cron entry for the pdftovec idle tick (host-tickets #13):
#   17 * * * * .../cron-guard.sh pdftovec-idle-tick .../idle-tick-pdftovec.sh >> /tmp/pdftovec-idle-tick.log 2>&1
# The web container has no cron daemon, so the host runs the gate inside it. Container down (ddev stopped or
# restarting) = a quiet skip, not an alert. Gate exit: 0 skip or wake ok, 2 a check failed, else claude's status.
set -uo pipefail
C=ddev-pdftovec-web
if [ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" != "true" ]; then
  echo "[$(date -Is)] SKIP: container $C not running"
  exit 0
fi
exec docker exec -u 1000 -w /var/www/html "$C" bash -lc \
  'python3 .claude/scripts/idle-tick-precheck.py --repo ProxiBlue/pdftovec --skip-issue 69 --exclude-label needs-owner \
     --repo-path /var/www/html -- .claude/scripts/idle-tick-wake.sh'
