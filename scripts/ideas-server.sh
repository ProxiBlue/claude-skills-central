#!/usr/bin/env bash
# The ONE Remote Control server on multivac: Lucas dictates an idea from the phone,
# a session in ~/ideas analyses it alone (no questions, no pushes) and commits the
# write-up for him to read at the PC. Every other session has
# remoteControlAtStartup false (Lucas 2026-12-08).
#
# Runs in tmux session "ideas". Idempotent: no-op if it is already up.
# Sessions: --permission-mode dontAsk + host/ideas-settings.json (deny anything not
# allow-listed; never prompt the phone). Instructions: ~/ideas/CLAUDE.md.
#
# Usage: ideas-server.sh [--stop]
set -euo pipefail

DIR="$HOME/ideas"
SETTINGS="$HOME/claude-skills-central/host/ideas-settings.json"
CLAUDE_BIN="$HOME/.local/bin/claude"

if [ "${1:-}" = "--stop" ]; then
  tmux kill-session -t ideas 2>/dev/null && echo "ideas: stopped" || echo "ideas: not running"
  exit 0
fi

if tmux has-session -t ideas 2>/dev/null; then
  echo "ideas: already running (tmux attach -t ideas)"
  exit 0
fi

[ -d "$DIR" ] || { echo "ideas: $DIR missing" >&2; exit 1; }
[ -f "$SETTINGS" ] || { echo "ideas: $SETTINGS missing" >&2; exit 1; }

tmux new-session -d -s ideas -c "$DIR" \
  "$CLAUDE_BIN remote-control --name ideas --spawn same-dir --capacity 3 \
     --permission-mode dontAsk --settings '$SETTINGS'; \
   echo 'ideas server exited'; sleep 86400"
echo "ideas: started (tmux attach -t ideas)"
