#!/usr/bin/env bash
# Headless idle-tick wake for pdftovec (host-tickets #13). Runs INSIDE the ddev web container, started by
# idle-tick-precheck.py only after the gate found unclaimed ready-to-code tickets (IDLE_TICK_READY).
# Replaces the in-session 17 * * * * ticker that lived in pdftovec-10 (5ccf6d05, owner 2026-12-09, dead since 12-11):
# same job, but a fresh `claude -p` per work tick, so idle hours cost no model call and no big-context re-read.
# Overlap: the gate holds its lock until this script returns, so one build at a time.
set -euo pipefail

cd /var/www/html
export CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1
export CLAUDE_CODE_SESSION_NAME="pdftovec-idle-tick"
READY="${IDLE_TICK_READY:-}"
MCP=()
[ -f "$HOME/.claude/mcp.json" ] && MCP=(--mcp-config "$HOME/.claude/mcp.json")

read -r -d '' PROMPT <<EOF || true
Hourly idle ticker, headless run (owner 2026-12-09; gate host-tickets #13). You are a fresh \`claude -p\` session:
no earlier context, nobody is watching, the process ends when you end your turn.
A script gate already checked: no other tick is running, and these ready-to-code tickets have no claim marker: ${READY}.

1. Take the next ticket from ranked queue #69 (gh issue view 69 --repo ProxiBlue/pdftovec): the first
   ready-to-code ticket nobody has claimed (no assignee, no open PR, no in-progress note, no branch/worktree with
   commits for it). Skip tickets labelled needs-owner and anything parked for the owner.
2. Claim it at once: a ticket comment (gh-comment-hidden.sh) whose first line starts with "CLAIMED idle tick".
3. Build it in a git worktree on feature/<ticket>_<scope> from local live, following .claude/plans/_idle-watcher.md
   steps 3-5 (tests first, targeted pytest, ruff, basedpyright, docs, CHANGELOG, security review for
   auth/uploads/payments/sandboxes/AI cost; FAIL or NEEDS-REVIEW = stop and report, no auto-fix).
4. Work in the foreground. Do not end your turn while a build, worker agent or test run you started is still going:
   anything left in the background dies with this process.
5. Open questions -> use the sensible default, write the choice down in the ticket and the READY TO MERGE chat;
   never stop to ask. Never push, merge into live, deploy or write to prod. Never edit files in the main working
   tree's live branch.
6. When done: commit on the branch, chatroom READY TO MERGE to the owner (new thread to host), ticket comment,
   log line in .claude/plans/_idle-watcher.md. If it cannot be finished (blocked, review failed), leave a STATUS
   ticket comment saying what is done and what is left, then stop. Never call a ticket done.
EOF

echo "[$(date -Is)] wake: ready=${READY}"
rc=0
timeout --kill-after=60 5h claude -p "$PROMPT" "${MCP[@]}" --permission-mode auto --name pdftovec-idle-tick \
  --output-format text || rc=$?
echo "[$(date -Is)] wake: claude exit ${rc}"
exit $rc
