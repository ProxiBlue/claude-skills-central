#!/bin/bash
# test-bloat-review-cron.sh <ddev project>
#
# Weekly unattended test-bloat-review, REVIEW mode only, in a DDEV project's web container.
# Host crontab (Lucas-approved, 2026-11-26; Monday 03:00 AWST):
#   0 3 * * 1 $HOME/claude-skills-central/scripts/cron-guard.sh test-bloat-review-<project> \
#     $HOME/claude-skills-central/scripts/test-bloat-review-cron.sh <project> >> $HOME/monitor/test-bloat-review.log 2>&1
#
# Flow:
#   1. This script picks the plan name: test-cleanup-<today>, or <today>b/c/... when that
#      directory already exists in the project (never write into another review's directory).
#   2. A headless Claude session in the container runs the skill (test-bloat-review,
#      "Unattended run (weekly cron)") and writes everything to a STAGING directory in the
#      container's /tmp. It cannot write inside the repo at all, and it posts nothing.
#   3. This script copies the staged plan to <repo>/.claude/plans/<name>/ and posts the staged
#      _thread.json as ONE chatroom thread to the owner's board. Apply mode never runs from here.
#
# Why staging: Claude Code refuses writes under .claude/ in dontAsk mode whatever the allow
# rules say (protected directory; probed 2026-11-26), so the session cannot write the plan
# in place. The copy and the POST here are fixed commands, not model decisions.
#
# Lock-down (the skill's hard limits say the same; this is belt and braces):
#   --setting-sources user,project  drops settings.local.json (hundreds of ad-hoc allows);
#                                   keeps the user plugins and the project's guard hooks
#   --permission-mode dontAsk       anything not allowed below is refused, nobody is asked
#   --allowedTools                  ONE comma-separated value (2.1.333+ refuses several). Read tools, Agent, read-only Bash, the skill's fixed
#                                   durations helper, file writes only in the staging dir and
#                                   the session scratchpad. Use Edit(path) rules: they cover
#                                   Write too, and Write(path) rules are ignored.
#   --disallowedTools               deny beats every allow in the project's settings.json
#                                   (which allows git commit/push, playwright test, ...)
# No graphiti write: the thread is the record; nightly ingest-chatroom adds it once acked.
#
# Exit: claude's own non-zero, 3 container down, 4 no valid staged _thread.json (a review and
# a skipped week both end with one, so none = the run did not work), 5 copy or post failed.
# cron-guard.sh alerts on any non-zero exit.
#
# DRY_RUN=1 prints the docker command and stops. PROBE_PROMPT=<text> swaps the prompt and
# OUTPUT_FORMAT=json shows permission_denials: use both to test the lock-down cheaply
# (a probe copies and posts nothing).
set -euo pipefail

PROJECT="${1:?usage: test-bloat-review-cron.sh <ddev project>}"
CONTAINER="ddev-${PROJECT}-web"
ROOT=/var/www/html
PLANS="$ROOT/.claude/plans"
PARTICIPANT="container-${PROJECT}-auto"
BOARD="${TEST_BLOAT_BOARD:-host}"
CHATROOM_URL="${PB_CHATROOM_REST_URL:-http://127.0.0.1:7476}"
STAGE_ROOT="/tmp/test-bloat-review/${PROJECT}"
FLEET_HELPER="$ROOT/.claude/plugins-seed/marketplaces/proxiblue-skills/skills/test-bloat-review/scripts/test-durations.js"
LOCAL_HELPER="$ROOT/.claude/skills/test-bloat-review/scripts/test-durations.js"

in_container() { docker exec -u 1000 -w "$ROOT" "$CONTAINER" "$@"; }

if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != "true" ]; then
    echo "$(date -Iseconds) $CONTAINER is not running; review skipped" >&2
    exit 3
fi

TODAY=$(date +%F)
NAME="test-cleanup-${TODAY}"
for suffix in "" b c d e f; do
    NAME="test-cleanup-${TODAY}${suffix}"
    in_container test -e "$PLANS/$NAME" || break
done
if in_container test -e "$PLANS/$NAME"; then
    echo "$(date -Iseconds) no free plan directory name for $TODAY" >&2
    exit 5
fi
STAGE="$STAGE_ROOT/$NAME"

ALLOW=(
    Read Glob Grep Agent TodoWrite
    "Edit(/${STAGE_ROOT}/**)" "Edit(//tmp/claude-*/**)"
    "Bash(git log:*)" "Bash(git diff:*)" "Bash(git status:*)" "Bash(git show:*)" "Bash(git ls-files:*)"
    "Bash(ls:*)" "Bash(wc:*)" "Bash(grep:*)" "Bash(cat:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(find:*)"
    "Bash(date:*)" "Bash(jq:*)" "Bash(sort:*)" "Bash(uniq:*)" "Bash(cut:*)" "Bash(stat:*)"
    "Bash(node ${FLEET_HELPER}:*)" "Bash(node ${LOCAL_HELPER}:*)"
)
DENY=(
    NotebookEdit WebFetch WebSearch mcp__plugin_pb-graphiti_graphiti__add_memory
    mcp__plugin_context-mode_context-mode
    "Edit(/${ROOT}/**)"
    "Bash(git commit:*)" "Bash(git push:*)" "Bash(git checkout:*)" "Bash(git switch:*)" "Bash(git stash:*)"
    "Bash(git reset:*)" "Bash(git rebase:*)" "Bash(git merge:*)" "Bash(git pull:*)" "Bash(git add:*)"
    "Bash(git rm:*)" "Bash(git clean:*)" "Bash(git restore:*)" "Bash(git tag:*)" "Bash(git branch:*)"
    "Bash(git worktree:*)" "Bash(git cherry-pick:*)" "Bash(git -C:*)"
    "Bash(npx:*)" "Bash(yarn:*)" "Bash(npm:*)" "Bash(pnpm:*)" "Bash(bin/test-parallel:*)"
    "Bash(bin/magento:*)" "Bash(php:*)" "Bash(mysql:*)" "Bash(node -e:*)" "Bash(ddev:*)" "Bash(docker:*)"
    "Bash(curl:*)" "Bash(wget:*)"
    "Bash(rm:*)" "Bash(mv:*)" "Bash(cp:*)" "Bash(sed -i:*)" "Bash(find * -delete*)" "Bash(find * -exec*)"
)
PROMPT="Run the test-bloat-review skill in REVIEW mode as the weekly unattended run (no user in this session). Follow its \"Unattended run (weekly cron)\" section, with these overrides from the cron wrapper:
1. Skip the week if the previous cleanup plan is unapproved or mid-apply (applied counts as done, open owner decisions carry forward). Never start apply mode.
2. This session cannot write inside the repository. The plan's final home is .claude/plans/${NAME}/, but WRITE every plan file to the staging directory ${STAGE}/ instead (same file names, _cleanup.md first). The wrapper copies it to .claude/plans/${NAME}/ after you finish. Cite the final path, not the staging path, in the plan and the thread.
3. Slice lists, judge findings and skeptic votes go under ${STAGE}/_work/ (tell every judge and skeptic that path; they cannot write anywhere else either).
4. Do NOT post to the chatroom and do not use curl. Write the thread as JSON {\"subject\": \"...\", \"body\": \"...\"} to ${STAGE}/_thread.json (headline numbers, the final plan path, owner decisions, side findings; for a skipped week, the reason). The wrapper posts it to the owner's board. This file is how the wrapper knows the run finished, so write it last, also when you skip or when something blocks the review (then say what blocked it).
5. Durations only through the skill's scripts/test-durations.js. No graphiti write.
6. A refused tool call is a hard limit: do not work around it; report it in the thread.
7. Bash is allowed only as plain read-only commands run from the repository root: git log/diff/status/show/ls-files, ls, wc, grep, cat, head, tail, find, sort, uniq, cut, stat, jq, date and the durations helper, alone or joined by pipes. Refused: git -C, shell loops, \$( ) substitution, redirects to files. Put this rule in every judge and skeptic brief, so they measure with the helper themselves."

CMD=(docker exec -u 1000 -w "$ROOT" "$CONTAINER" bash -lc 'exec claude "$@"' _
    -p "${PROBE_PROMPT:-$PROMPT}"
    --setting-sources user,project
    --permission-mode dontAsk
    --allowedTools "$(IFS=,; echo "${ALLOW[*]}")"
    --disallowedTools "$(IFS=,; echo "${DENY[*]}")"
    --output-format "${OUTPUT_FORMAT:-text}")

if [ "${DRY_RUN:-}" = 1 ]; then
    printf '%q ' "${CMD[@]}"; echo
    exit 0
fi

# Fresh staging dir per run (this script's own directory in the container's /tmp).
in_container rm -rf "$STAGE_ROOT"
in_container mkdir -p "$STAGE/_work"

echo "$(date -Iseconds) test-bloat-review start: $PROJECT plan=$NAME"
"${CMD[@]}"
echo "$(date -Iseconds) test-bloat-review end: $PROJECT"

if [ -n "${PROBE_PROMPT:-}" ]; then
    echo "probe run: nothing copied, nothing posted; staging left in $CONTAINER:$STAGE_ROOT"
    exit 0
fi

# The thread body: valid JSON with a subject and a body, or the run did not finish.
THREAD_JSON=$(in_container cat "$STAGE/_thread.json" 2>/dev/null || true)
PAYLOAD=$(printf '%s' "$THREAD_JSON" | BOARD="$BOARD" python3 -c '
import json, os, sys
try:
    d = json.load(sys.stdin)
    subject, body = str(d["subject"]).strip(), str(d["body"]).strip()
    assert subject and body
except Exception:
    sys.exit(1)
print(json.dumps({"to": os.environ["BOARD"], "subject": subject[:200], "body": body}))
') || {
    echo "$(date -Iseconds) no valid $STAGE/_thread.json: the review did not finish" >&2
    exit 4
}

# Copy the staged plan into the repo, unless the run staged only the thread (a skipped week).
STAGED_FILES=$(in_container find "$STAGE" -type f ! -name _thread.json ! -path "$STAGE/_work/*" | wc -l)
if [ "$STAGED_FILES" -gt 0 ]; then
    in_container test ! -e "$PLANS/$NAME" || { echo "$PLANS/$NAME appeared during the run; plan left in staging" >&2; exit 5; }
    in_container cp -r "$STAGE" "$PLANS/$NAME" || { echo "copy to $PLANS/$NAME failed" >&2; exit 5; }
    echo "$(date -Iseconds) plan copied to .claude/plans/$NAME ($STAGED_FILES files + _work)"
else
    echo "$(date -Iseconds) no plan files staged (skipped week or blocked run); thread only"
fi

RESPONSE=$(printf '%s' "$PAYLOAD" | curl -s -f -X POST "$CHATROOM_URL/api/threads" \
    -H 'Content-Type: application/json' -H "X-PB-Chatroom-Participant: ${PARTICIPANT}" --data-binary @-) || {
    echo "$(date -Iseconds) chatroom POST failed; thread body is in $CONTAINER:$STAGE/_thread.json" >&2
    exit 5
}
echo "$(date -Iseconds) thread opened: $(printf '%s' "$RESPONSE" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id") or d.get("thread_id") or d)' 2>/dev/null || echo "$RESPONSE")"
