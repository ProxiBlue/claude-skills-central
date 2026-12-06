#!/usr/bin/env bash
# safe-shutdown / safe-reboot: check what a shutdown would break, write a resume snapshot, then power off or reboot.
# Lucas 2026-12-06: "on a shutdown or reboot we write out a resume file, and on start we read it back".
#   - running tests (tests-running)          -> refuses unless --force
#   - Graphiti still processing its queue     -> warns: the queue is in memory and a shutdown drops it
#   - motion-local / voice-local busy         -> warns: a render or voice job would be lost
# Then scripts/resume-snapshot.py --reason "...", and systemctl poweroff/reboot.
# After the boot, hooks/resume-brief.sh shows that snapshot to the first host Claude session.
# usage: safe-shutdown [--force] [--dry-run]      (safe-reboot = the same, rebooting)
set -u
DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ACTION=poweroff; [[ "$(basename "$0")" == *reboot* ]] && ACTION=reboot
FORCE=0; DRY=0
for a in "$@"; do case "$a" in --force) FORCE=1;; --dry-run) DRY=1;; --reboot) ACTION=reboot;; esac; done
warn=0
if command -v tests-running >/dev/null; then
  t=$(tests-running 2>&1)
  if ! grep -q 'No test runs' <<<"$t"; then
    echo "Tests are running:"; echo "$t"
    [ "$FORCE" -eq 1 ] || { echo "Not shutting down. Wait for them, or run again with --force."; exit 1; }
  fi
fi
g=$(docker logs --since 5m graphiti-mcp 2>&1 | grep -c 'Processing episode')
if [ "${g:-0}" -gt 0 ]; then
  echo "Graphiti processed $g episodes in the last 5 minutes. Its queue is in memory: a shutdown drops what is left,"
  echo "and the ingest scripts have already marked those chunks as seen."; warn=1
fi
for svc in motion-local:8812 voice-local:8811; do
  name=${svc%%:*}; port=${svc##*:}
  if curl -s -m 3 "http://127.0.0.1:$port/health" | grep -q '"busy": true'; then echo "$name is busy: its current job would be lost."; warn=1; fi
done
if [ "$warn" -eq 1 ] && [ "$FORCE" -eq 0 ]; then
  if [ -t 0 ]; then read -r -p "Shut down anyway? [y/N] " yn; [[ "$yn" == [yY]* ]] || { echo "Cancelled."; exit 1; }
  else echo "Not interactive and something is busy: run again with --force."; exit 1; fi
fi
python3 "$DIR/resume-snapshot.py" --reason "safe-$ACTION"
if [ "$DRY" -eq 1 ]; then echo "dry run: would run systemctl $ACTION"; exit 0; fi
echo "Snapshot written. systemctl $ACTION in 3 s (Ctrl-C to stop)."; sleep 3
exec systemctl "$ACTION"
