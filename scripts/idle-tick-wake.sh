#!/usr/bin/env bash
# Headless idle-tick wake for pdftovec (host-tickets #13). Runs INSIDE the ddev web container, started by
# idle-tick-precheck.py only after the gate found unclaimed ready-to-code tickets (IDLE_TICK_READY).
# Replaces the in-session 17 * * * * ticker that lived in pdftovec-10 (5ccf6d05, owner 2026-12-09, dead since 12-11):
# same job, but a fresh `claude -p` per work tick, so idle hours cost no model call and no big-context re-read.
# Overlap: the gate holds its lock until this script returns, so one build at a time.
# Ticket flow (pdftovec #356, owner 2026-12-26): IDLE_TICK_PLAN = ready-to-plan tickets. They are planned first
# (short, and the focus panel can react while the build runs), then one ready-to-code ticket is built.
# The host cron runs two ticks: a plan tick (gate --plan-only, own lock, READY empty) and the build tick (PLAN
# empty), so a plan never waits behind a build that holds the build lock for hours.
set -euo pipefail

cd /var/www/html
export CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1
READY="${IDLE_TICK_READY:-}"
PLAN="${IDLE_TICK_PLAN:-}"
NAME="pdftovec-idle-tick"; LIMIT=5h
[ -z "$READY" ] && [ -n "$PLAN" ] && { NAME="pdftovec-idle-plan"; LIMIT=90m; }
export CLAUDE_CODE_SESSION_NAME="$NAME"
MCP=()
[ -f "$HOME/.claude/mcp.json" ] && MCP=(--mcp-config "$HOME/.claude/mcp.json")

read -r -d '' PROMPT <<EOF || true
Hourly idle ticker, headless run (owner 2026-12-09; gate host-tickets #13). You are a fresh \`claude -p\` session:
no earlier context, nobody is watching, the process ends when you end your turn.
A script gate already checked: no other tick is running, and nobody has claimed these tickets.
Tickets to PLAN (label ready-to-plan): ${PLAN:-none}
Tickets to BUILD (label ready-to-code): ${READY:-none}

Ticket flow (owner 2026-12-26, #356). One stage label at a time: ready-to-plan = write the plan, no code;
ready-to-focus = the focus panel has the plan, do nothing; ready-to-code = build. HARD RULE: never build a ticket
that carries ready-to-plan or ready-to-focus, whatever else it carries, and never write code for a plan ticket.

PART A, plan stage. Do this first, for every ticket in the PLAN list (skip part A when the list is "none"):
A1. Read it: gh issue view <N> --repo ProxiBlue/pdftovec --json title,body,labels,comments. You need the ticket
    body, the PB Product triage comment (contains <!-- pb-product-triage -->: evidence, likely fix, and any
    "Plan must answer:" points), every comment containing <!-- pb-plan --> or <!-- pb-plan-panel -->, and
    every OTHER comment newer than the newest <!-- pb-plan --> comment (not triage, plan or panel): that is the
    owner or a person saying why the ticket is back at ready-to-plan. Call these the "send-back comments".
A2. If the ticket no longer carries ready-to-plan, or carries ready-to-focus: leave it alone.
A3. If there is a <!-- pb-plan --> comment newer than the newest <!-- pb-plan-panel --> comment (or a plan and
    no panel comment at all) AND there is no send-back comment: the label swap failed last time. Do A6 only.
    Never plan the same round twice. With a send-back comment, always go on to A4 and revise.
A4. Write the plan. Read the code the triage points at first, so the steps are real. The focus panel sees only
    this comment and the ticket body, so it must stand alone. Sections, in this order:
    "What the customer gets" (their words, no internal names, what they see and do, what it costs them under
    the current price rules), "Expected outcome" (what is different for the customer and for the shop when it
    is live, and how we will know), "Steps" (the build, in order, with the files or areas touched and the
    tests), "Answers" (one line per "Plan must answer:" point: the choice made and why),
    "Changes since the last round" (any round after the first: every line under "Changes asked" in the newest
    <!-- pb-plan-panel --> comment, and every point in a send-back comment, each with what the plan now does
    about it, or why not; the owner's send-back comment outranks the panel), "Open points"
    (only what nobody but the owner can decide).
A5. Post it as ONE comment whose first line is exactly <!-- pb-plan --> , with the helper:
    .claude/scripts/gh-comment-hidden.sh ProxiBlue/pdftovec <N> "\$(cat <plan file in /tmp>)"
    A plan may be as long as it needs: the 5-line rule is for status notes. No CLAIMED or STATUS comment in the
    plan stage, and no line of the plan may start with CLAIMED, WIP, STATUS, READY TO MERGE or MERGED.
A6. Move it: gh issue edit <N> --repo ProxiBlue/pdftovec --add-label ready-to-focus --remove-label ready-to-plan
A7. No worktree, no branch, no commit, no file change in the repo for a plan ticket.

PART B, build stage. Only when the BUILD list is not "none"; one ticket per run:
1. Take the next ticket from ranked queue #69 (gh issue view 69 --repo ProxiBlue/pdftovec): the first
   ready-to-code ticket nobody has claimed (no assignee, no open PR, no claim comment in force, no branch/worktree with
   commits for it). For comments the newest claim or release line decides: "RELEASED: why" or the owner's
   "Needs build" / "nobody is working on it" voids every claim, READY TO MERGE or MERGED note above it; a STATUS
   note is not a claim; a CLAIMED note over 24 hours old with no comment after it is a dead run's. Still read
   the notes: work that is already built or waits on the owner is not yours to build again.
   Found one already built on local live: comment "MERGED <commit>: already on local live, owner to close"
   (not STATUS, which would leave it in this list every hour) and take the next. Skip tickets labelled needs-owner, ready-to-plan or ready-to-focus and anything parked for
   the owner. If the ticket has a <!-- pb-plan --> comment, the newest one is the scope the panel passed: build
   that, and make the plan folder from it.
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

echo "[$(date -Is)] wake: ready=${READY} plan=${PLAN}"
rc=0
timeout --kill-after=60 "$LIMIT" claude -p "$PROMPT" "${MCP[@]}" --permission-mode auto --name "$NAME" \
  --output-format text || rc=$?
echo "[$(date -Is)] wake: claude exit ${rc}"
exit $rc
