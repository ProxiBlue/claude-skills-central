#!/usr/bin/env bash
# Tests for idle-tick-precheck.py (host-tickets #13). Fixture-driven: a fake `gh` on PATH, a temp session registry,
# a temp git repo. No network, no real session is woken.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$HERE/idle-tick-precheck.py"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n  %s\n' "$1" "$2"; fail=1; }

mkdir -p "$T/bin" "$T/reg" "$T/state"
# fake gh: `gh issue list ...` prints $GH_ISSUES, `gh pr list ...` prints $GH_PRS; GH_FAIL=issue|pr makes that call fail
cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case "$1 $2" in
  "issue list") [ "${GH_FAIL:-}" = issue ] && { echo "HTTP 401: Bad credentials" >&2; exit 1; }; cat "$GH_ISSUES" ;;
  "pr list")    [ "${GH_FAIL:-}" = pr ] && { echo "HTTP 502" >&2; exit 1; }; cat "${GH_PRS:-/dev/null}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
SH
chmod +x "$T/bin/gh"
echo '[]' > "$T/prs-none.json"

NOW_MS=$(( $(date +%s) * 1000 ))
sess() { # $1 pid  $2 name  $3 status   (a pidDomain that is never this namespace: liveness unknown, like a container)
  cat > "$T/reg/$1.json" <<JSON
{"pid":$1,"sessionId":"sid-$1","name":"$2","status":"$3","statusUpdatedAt":$NOW_MS,"updatedAt":$NOW_MS,
 "pidDomain":"linux:test:pid:[1]","cwd":"/var/www/html"}
JSON
}
issue() { # $1 number  $2 labels csv  $3 assignees csv  $4 comment bodies separated by |
  python3 - "$@" <<'PY'
import json, sys
n, labels, assg, comments = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else ""
print(json.dumps({"number": int(n), "title": f"ticket {n}",
                  "labels": [{"name": x} for x in labels.split(",") if x],
                  "assignees": [{"login": x} for x in assg.split(",") if x],
                  "comments": [{"body": b} for b in comments.split("|") if b]}))
PY
}
issues() { printf '[%s]\n' "$(IFS=,; echo "$*")"; }

run() { # env: ISSUES file, PRS file (opt), GH_FAIL (opt); args passed through
  PATH="$T/bin:$PATH" GH_CALLS="$T/gh-calls" GH_ISSUES="${ISSUES:-$T/none.json}" GH_PRS="${PRS:-$T/prs-none.json}" \
  GH_FAIL="${GH_FAIL:-}" IDLE_TICK_REGISTRY="$T/reg" IDLE_TICK_STATE="$T/state" python3 "$S" "$@"
}
BASE=(--repo acme/shop --session ticker)

echo '[]' > "$T/none.json"
issues "$(issue 12 ready-to-code '' '')" "$(issue 15 ready-to-code,bug '' 'INFO: looked at it')" > "$T/ready.json"
sess 100 ticker idle

# --- ready ------------------------------------------------------------------
ISSUES="$T/ready.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 0 ] && [[ "$out" == WAKE:* && "$out" == *"#12"* && "$out" == *"#15"* ]] && ok "ready ticket + idle session: WAKE, exit 0" || bad "ready" "rc=$rc out=$out"

ISSUES="$T/ready.json" out=$(run "${BASE[@]}" -- sh -c 'echo woke > "$0"; exit 0' "$T/woke"); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/woke" 2>/dev/null)" = woke ] && ok "ready: the wake command runs" || bad "wake runs" "rc=$rc out=$out"

ISSUES="$T/ready.json" run "${BASE[@]}" -- sh -c 'exit 7' >/dev/null 2>&1; rc=$?
[ "$rc" = 7 ] && ok "a failing wake command's exit status is passed on" || bad "wake rc" "rc=$rc"

# --- empty ------------------------------------------------------------------
rm -f "$T/woke"
ISSUES="$T/none.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: no ready ticket"* ]] && ok "empty queue: SKIP, exit 1 in check mode" || bad "empty check" "rc=$rc out=$out"

ISSUES="$T/none.json" out=$(run "${BASE[@]}" -- sh -c 'echo woke > "$0"' "$T/woke"); rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/woke" ] && ok "empty queue with a wake command: exit 0, command NOT run" || bad "empty wake" "rc=$rc out=$out"

# --- claimed tickets do not count --------------------------------------------
issues "$(issue 20 ready-to-code lucas '')" \
       "$(issue 21 ready-to-code '' 'CLAIMED (host loop 12-18). building')" \
       "$(issue 22 ready-to-code '' '<!-- pb-product-triage -->|READY TO MERGE: built, tests green')" \
       "$(issue 23 ready-to-code,needs-owner '' '')" \
       "$(issue 69 ready-to-code '' '')" > "$T/claimed.json"
ISSUES="$T/claimed.json" out=$(run "${BASE[@]}" --exclude-label needs-owner --skip-issue 69); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: no ready ticket"* ]] && ok "assignee, claim note, merge note, excluded label, skipped issue: none ready" || bad "claimed" "rc=$rc out=$out"

issues "$(issue 30 ready-to-code '' '<!-- pb-product-triage -->
### Triage: **P3**
STATUS: this word sits inside the triage comment')" > "$T/triage.json"
ISSUES="$T/triage.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"#30"* ]] && ok "the triage bot's comment is not a claim" || bad "triage comment" "rc=$rc out=$out"

issues "$(issue 31 ready-to-code '' 'We could claim this later. Status unclear.')" > "$T/prose.json"
ISSUES="$T/prose.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 0 ] && ok "a claim word in the middle of prose is not a claim (prefix only)" || bad "prose" "rc=$rc out=$out"

# open PR naming the ticket
issues "$(issue 40 ready-to-code '' '')" > "$T/pr.json"
echo '[{"number":3,"title":"Fix (#40)","body":"","headRefName":"x"}]' > "$T/prs-title.json"
ISSUES="$T/pr.json" PRS="$T/prs-title.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && ok "an open PR naming the ticket claims it" || bad "pr title" "rc=$rc out=$out"
echo '[{"number":4,"title":"other","body":"","headRefName":"feature/40_fix"}]' > "$T/prs-branch.json"
ISSUES="$T/pr.json" PRS="$T/prs-branch.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && ok "an open PR whose branch names the ticket claims it" || bad "pr branch" "rc=$rc out=$out"
echo '[{"number":5,"title":"Fix #400 and #140","body":"","headRefName":"feature/401_x"}]' > "$T/prs-other.json"
ISSUES="$T/pr.json" PRS="$T/prs-other.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 0 ] && ok "#400 / #140 / feature/401 do not claim #40" || bad "pr other number" "rc=$rc out=$out"

# local branch naming the ticket, with commits
R="$T/repo"; git init -q -b live "$R"; git -C "$R" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
git -C "$R" branch feature/40_fix
ISSUES="$T/pr.json" out=$(run "${BASE[@]}" --repo-path "$R" --base live); rc=$?
[ "$rc" = 0 ] && ok "a branch with no commits ahead of base does not claim" || bad "empty branch" "rc=$rc out=$out"
git -C "$R" -c user.name=t -c user.email=t@t commit -q --allow-empty -m work
git -C "$R" branch -f feature/40_fix HEAD; git -C "$R" reset -q --hard HEAD~1
ISSUES="$T/pr.json" out=$(run "${BASE[@]}" --repo-path "$R" --base live); rc=$?
[ "$rc" = 1 ] && ok "a branch naming the ticket with commits ahead of base claims it" || bad "branch claims" "rc=$rc out=$out"

# --- busy / unavailable session ---------------------------------------------
for st in busy waiting shell; do
  sess 100 ticker "$st"
  ISSUES="$T/ready.json" out=$(run "${BASE[@]}"); rc=$?
  [ "$rc" = 1 ] && [[ "$out" == "SKIP: session ticker is $st"* ]] && ok "session $st: SKIP" || bad "session $st" "rc=$rc out=$out"
done
rm -f "$T/reg/100.json"
ISSUES="$T/ready.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: session ticker not found"* ]] && ok "session not in the registry: SKIP" || bad "unavailable" "rc=$rc out=$out"

# two entries with one name: the newest one decides
sess 100 ticker idle
python3 - "$T/reg/101.json" "$NOW_MS" <<'PY'
import json, sys
json.dump({"pid": 101, "sessionId": "sid-101", "name": "ticker", "status": "busy", "statusUpdatedAt": int(sys.argv[2]) + 5000,
           "updatedAt": int(sys.argv[2]) + 5000, "pidDomain": "linux:test:pid:[1]"}, open(sys.argv[1], "w"))
PY
ISSUES="$T/ready.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"is busy"* ]] && ok "same name twice: the most recently updated entry decides" || bad "newest entry" "rc=$rc out=$out"
rm -f "$T/reg/101.json"

# a dead pid in this pid namespace is not a session
python3 - "$T/reg" <<'PY'
import json, os, sys
reg = sys.argv[1]
me = {"pid": os.getpid(), "name": "probe", "status": "idle",                    # this pid is gone when python exits
      "pidDomain": "linux:here:" + os.readlink("/proc/self/ns/pid")}
json.dump(me, open(f"{reg}/probe.json", "w"))
PY
ISSUES="$T/ready.json" out=$(run --repo acme/shop --session probe); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: session probe not found"* ]] && ok "registry entry whose pid is dead here: not found" || bad "dead pid" "rc=$rc out=$out"
rm -f "$T/reg/probe.json"

# the session check runs first: a busy session costs no gh call
sess 100 ticker busy; : > "$T/gh-calls"
ISSUES="$T/ready.json" run "${BASE[@]}" >/dev/null; [ ! -s "$T/gh-calls" ] && ok "busy session: no gh call made" || bad "gh called while busy" "$(cat "$T/gh-calls")"
sess 100 ticker idle

# --- a failed check never wakes ----------------------------------------------
rm -f "$T/woke"
ISSUES="$T/ready.json" GH_FAIL=issue out=$(run "${BASE[@]}" -- sh -c 'echo woke > "$0"' "$T/woke" 2>&1); rc=$?
[ "$rc" = 2 ] && [ ! -e "$T/woke" ] && [[ "$out" == *"FAIL:"* && "$out" == *"401"* ]] && ok "gh issue list fails: FAIL, exit 2, no wake" || bad "gh fail" "rc=$rc out=$out"
ISSUES="$T/ready.json" GH_FAIL=pr out=$(run "${BASE[@]}" 2>&1); rc=$?
[ "$rc" = 2 ] && ok "gh pr list fails: FAIL, exit 2" || bad "pr fail" "rc=$rc out=$out"
echo 'not json' > "$T/garbage.json"
ISSUES="$T/garbage.json" out=$(run "${BASE[@]}" 2>&1); rc=$?
[ "$rc" = 2 ] && ok "unreadable gh output: FAIL, exit 2" || bad "garbage" "rc=$rc out=$out"
ISSUES="$T/ready.json" IDLE_TICK_REGISTRY="$T/nope" out=$(PATH="$T/bin:$PATH" GH_CALLS="$T/gh-calls" GH_ISSUES="$T/ready.json" GH_PRS="$T/prs-none.json" IDLE_TICK_REGISTRY="$T/nope" IDLE_TICK_STATE="$T/state" python3 "$S" "${BASE[@]}" 2>&1); rc=$?
[ "$rc" = 2 ] && ok "no session registry at all: FAIL, exit 2" || bad "no registry" "rc=$rc out=$out"

# --- headless (no --session): registry not consulted, lock still guards -------
GH_FAIL=""
HL=(--repo acme/shop)
rm -f "$T/woke-h"
ISSUES="$T/ready.json" out=$(PATH="$T/bin:$PATH" GH_CALLS="$T/gh-calls" GH_ISSUES="$T/ready.json" GH_PRS="$T/prs-none.json" IDLE_TICK_REGISTRY="$T/nope" IDLE_TICK_STATE="$T/state" python3 "$S" "${HL[@]}" -- sh -c 'echo "$IDLE_TICK_READY" > "$0"' "$T/woke-h"); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/woke-h" 2>/dev/null)" = "12 15" ] && [[ "$out" == *"headless"* ]] && ok "headless: no registry needed, WAKE, CMD gets IDLE_TICK_READY" || bad "headless wake" "rc=$rc out=$out ready=$(cat "$T/woke-h" 2>/dev/null)"
ISSUES="$T/none.json" out=$(run "${HL[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: no ready ticket"* ]] && ok "headless: empty queue: SKIP" || bad "headless empty" "rc=$rc out=$out"
ISSUES="$T/ready.json" run "${HL[@]}" -- sh -c 'sleep 3' >/dev/null 2>&1 &
hslow=$!
sleep 1
ISSUES="$T/ready.json" out=$(run "${HL[@]}" -- sh -c 'echo woke > "$0"' "$T/woke-h2"); rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/woke-h2" ] && [[ "$out" == "SKIP: previous tick still running"* ]] && ok "headless: overlapping tick: SKIP" || bad "headless overlap" "rc=$rc out=$out"
wait "$hslow"

# --- overlapping ticks -------------------------------------------------------
GH_FAIL=""   # the prefix assignments above are plain shell variables: clear the failure switch
rm -f "$T/woke2"
ISSUES="$T/ready.json" run "${BASE[@]}" -- sh -c 'sleep 3' >/dev/null 2>&1 &
slow=$!
for _ in $(seq 1 40); do grep -q '"decision": "wake"' "$T/state/idle-tick-precheck.log" 2>/dev/null && [ -n "$(tail -1 "$T/state/idle-tick-precheck.log" | grep wake)" ] && break; sleep 0.05; done
sleep 0.3
ISSUES="$T/ready.json" out=$(run "${BASE[@]}" -- sh -c 'echo woke > "$0"' "$T/woke2"); rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/woke2" ] && [[ "$out" == "SKIP: previous tick still running"* ]] && ok "a tick while the last wake still runs: SKIP" || bad "overlap" "rc=$rc out=$out"
wait "$slow"

# --- ticket flow: plan, focus panel, code (pdftovec #356) ----------------------
PLANB='<!-- pb-plan -->
## Plan
STATUS of the build: nothing built yet
WIP notes for the panel'
PANELB='<!-- pb-plan-panel -->
### Focus panel on the plan, round 1: changes asked
STATUS: the panel wants the price shown first'
issues "$(issue 40 ready-to-plan '' '')" \
       "$(issue 41 ready-to-plan,needs-owner '' '')" \
       "$(issue 42 ready-to-plan '' "INFO: older note|$PLANB|$PANELB")" \
       "$(issue 43 ready-to-plan,ready-to-focus '' "$PLANB")" \
       "$(issue 44 ready-to-code,ready-to-focus '' '')" \
       "$(issue 45 ready-to-code,ready-to-plan '' '')" \
       "$(issue 46 ready-to-code '' "$PLANB|$PANELB")" \
       "$(issue 47 ready-to-plan '' 'CLAIMED by html-8d, planning by hand')" \
       "$(issue 48 ready-to-plan lucas '')" > "$T/flow.json"
FLOW=("${BASE[@]}" --exclude-label needs-owner --plan-label ready-to-plan)
ISSUES="$T/flow.json" out=$(run "${FLOW[@]}"); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"1 ready (#46)"* && "$out" == *"3 to plan (#40, #42, #45)"* ]] \
  && ok "flow: plan tickets and build tickets are reported apart" || bad "flow split" "rc=$rc out=$out"
[[ "$out" != *"#41"* ]] && ok "flow: a plan ticket with needs-owner is skipped" || bad "flow needs-owner" "$out"
[[ "$out" == *"#42"* ]] && ok "flow: revision round found, plan and panel comments are not claims" || bad "flow round 2" "$out"
[[ "$out" != *"#43"* && "$out" != *"#44"* ]] && ok "flow: a ticket with ready-to-focus is never planned or built" || bad "flow focus" "$out"
[[ "$out" != *"ready (#45"* && "$out" != *"ready (#46, #45"* && "$out" == *"to plan"*"#45"* ]] && ok "flow: ready-to-code plus ready-to-plan (owner sent it back) is planned, never built" || bad "flow plan not build" "$out"
[[ "$out" == *"#46"* ]] && ok "flow: a passed plan's comments do not block the build" || bad "flow build after plan" "$out"
[[ "$out" != *"#47"* && "$out" != *"#48"* ]] && ok "flow: a claimed or assigned plan ticket is skipped" || bad "flow claimed plan" "$out"

ISSUES="$T/flow.json" out=$(run "${FLOW[@]}" -- sh -c 'echo "b=$IDLE_TICK_READY p=$IDLE_TICK_PLAN" > "$0"' "$T/stages"); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/stages" 2>/dev/null)" = "b=46 p=40 42 45" ] && ok "flow: CMD gets IDLE_TICK_READY and IDLE_TICK_PLAN" || bad "flow env" "rc=$rc $(cat "$T/stages" 2>/dev/null)"

ISSUES="$T/flow.json" out=$(run "${BASE[@]}" --exclude-label needs-owner); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"1 ready (#46)"* && "$out" != *"to plan"* && "$out" != *"#44"* && "$out" != *"#45"* ]] \
  && ok "flow: without --plan-label nothing is planned, and flow tickets are still never buildable" || bad "flow off" "rc=$rc out=$out"

issues "$(issue 40 ready-to-plan '' '')" > "$T/planonly.json"
echo '[{"number":9,"title":"Plan for #40","body":"","headRefName":"feature/x"}]' > "$T/prs-plan.json"
ISSUES="$T/planonly.json" out=$(run "${FLOW[@]}"); rc=$?
[ "$rc" = 0 ] && [[ "$out" == "WAKE: 1 to plan (#40)"* ]] && ok "flow: a plan ticket alone wakes the tick" || bad "flow plan only" "rc=$rc out=$out"
ISSUES="$T/planonly.json" PRS="$T/prs-plan.json" out=$(run "${FLOW[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: no ready ticket"*"or ready-to-plan"* ]] && ok "flow: an open PR naming a plan ticket claims it" || bad "flow pr claim" "rc=$rc out=$out"

PRS="$T/prs-none.json"   # the PR fixture above names #40
ISSUES="$T/flow.json" out=$(run "${FLOW[@]}" --plan-only -- sh -c 'echo "b=$IDLE_TICK_READY p=$IDLE_TICK_PLAN" > "$0"' "$T/planonly-env"); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/planonly-env" 2>/dev/null)" = "b= p=40 42 45" ] && ok "flow: --plan-only reports no build ticket" || bad "plan-only env" "rc=$rc $(cat "$T/planonly-env" 2>/dev/null)"
ISSUES="$T/ready.json" out=$(run "${FLOW[@]}" --plan-only); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: no ready ticket"*"(label ready-to-plan)" ]] && ok "flow: --plan-only with only build tickets: SKIP" || bad "plan-only skip" "rc=$rc out=$out"
ISSUES="$T/flow.json" run "${BASE[@]}" -- sh -c 'sleep 3' >/dev/null 2>&1 & building=$!
sleep 1
ISSUES="$T/flow.json" out=$(run "${FLOW[@]}" --plan-only); rc=$?
[ "$rc" = 0 ] && [[ "$out" == "WAKE: 3 to plan"* ]] && ok "flow: a plan tick does not wait behind a running build" || bad "plan-only lock" "rc=$rc out=$out"
ISSUES="$T/flow.json" out=$(run "${BASE[@]}"); rc=$?
[ "$rc" = 1 ] && [[ "$out" == "SKIP: previous tick still running"* ]] && ok "flow: a second build tick still waits" || bad "build lock kept" "rc=$rc out=$out"
wait "$building"
out=$(run --repo acme/shop --plan-only 2>&1); rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"--plan-only needs --plan-label"* ]] && ok "flow: --plan-only without --plan-label is refused" || bad "plan-only args" "rc=$rc out=$out"

# --- newest claim or release wins; a dead claim expires (Lucas 2026-12-27, pdftovec #26 and #386) --------------
at() { # $1 number  then pairs: hours-ago body   (comments with createdAt, in the order given)
  python3 - "$@" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
n, rest = int(sys.argv[1]), sys.argv[2:]
now = datetime.now(timezone.utc)
cs = [{"body": b, "createdAt": (now - timedelta(hours=float(h))).strftime("%Y-%m-%dT%H:%M:%SZ")}
      for h, b in zip(rest[::2], rest[1::2])]
print(json.dumps({"number": n, "title": f"ticket {n}", "labels": [{"name": "ready-to-code"}], "assignees": [],
                  "comments": cs}))
PY
}
free()  { issues "$2" > "$T/c.json"; out=$(ISSUES="$T/c.json" run "${BASE[@]}" "${@:3}"); rc=$?
          [ "$rc" = 0 ] && ok "free: $1" || bad "free: $1" "rc=$rc out=$out"; }
taken() { issues "$2" > "$T/c.json"; out=$(ISSUES="$T/c.json" run "${BASE[@]}" "${@:3}"); rc=$?
          [ "$rc" = 1 ] && ok "claimed: $1" || bad "claimed: $1" "rc=$rc out=$out"; }

free  "claims, then the owner's 'Needs build' (#26)" "$(at 26 40 'CLAIMED idle tick' 38 'READY TO MERGE feature/26_x' 30 'IN PROGRESS: slice 2' \
        2 'Needs build: slice 2. Earlier claim, merge and progress notes above are void; nobody is working on it')"
free  "only a STATUS note (#386)" "$(at 386 13 'STATUS: found more places')"
free  "RELEASED: after a claim" "$(at 50 3 'CLAIMED idle tick' 1 'RELEASED: builder stopped')"
free  "'nobody is working on it' in the middle of a line" "$(at 50 3 'CLAIMED idle tick' 1 'Checked: nobody is working on it.')"
free  "date order decides, not list order" "$(at 50 1 'RELEASED: void' 3 'CLAIMED idle tick')"
taken "claim, then READY TO MERGE" "$(at 51 5 'CLAIMED idle tick' 1 'READY TO MERGE feature/51_x')"
taken "claimed again after a release" "$(at 51 5 'CLAIMED a' 3 'RELEASED: stopped' 1 'CLAIMED b')"
taken "a STATUS note after a claim does not free it" "$(at 51 5 'CLAIMED idle tick' 1 'STATUS: blocked, review failed')"
taken "'Released to live' is news, not a release" "$(at 51 5 'MERGED local live' 1 'Released to live 2026-12-27')"
taken "one comment, last line wins" "$(at 51 1 $'RELEASED: old claim\nCLAIMED idle tick')"
taken "a release word inside the triage comment is ignored" "$(at 51 5 'CLAIMED x' 1 $'<!-- pb-product-triage -->\nNEEDS BUILD: yes')"

free  "CLAIMED over 24 h ago, nothing said since" "$(at 52 25 'CLAIMED idle tick')"
free  "old claim, only the triage bot spoke since" "$(at 52 30 'CLAIMED idle tick' 2 '<!-- pb-product-triage --> P2')"
taken "CLAIMED under 24 h ago" "$(at 52 23 'CLAIMED idle tick')"
taken "old claim, but a later note says it was finished" "$(at 52 90 'CLAIMED idle tick' 80 'Done. Merged to local live, not pushed')"
taken "READY TO MERGE never expires" "$(at 52 900 'READY TO MERGE feature/52_x')"
taken "--stale-hours 0 turns expiry off" "$(at 52 900 'CLAIMED idle tick')" --stale-hours 0
taken "a claim with no date never expires" "$(issue 52 ready-to-code '' 'CLAIMED idle tick')"
git -C "$R" branch -f feature/52_x "$(git -C "$R" for-each-ref --format='%(objectname)' --sort=-committerdate refs/heads --no-merged live | head -1)"
taken "old claim whose branch has commits" "$(at 52 25 'CLAIMED idle tick')" --repo-path "$R" --base live

# A branch left behind by a builder who handed the ticket back does not claim it (#396, #257, #117, #299).
TIP="$(git -C "$R" for-each-ref --format='%(objectname)' --sort=-committerdate refs/heads --no-merged live | head -1)"
git -C "$R" branch -f feature/53_x "$TIP"; git -C "$R" branch -f feature/54_x "$TIP"
free  "RELEASED ticket whose branch has commits (#396)" "$(at 53 30 'CLAIMED idle tick' 20 'RELEASED: owner rejected, replan on the branch')" --repo-path "$R" --base live
free  "IN PROGRESS over 24 h ago whose branch has commits (#257)" "$(at 54 25 'IN PROGRESS: slice 1; left: slices 2-4')" --repo-path "$R" --base live
taken "IN PROGRESS under 24 h ago whose branch has commits" "$(at 54 5 'IN PROGRESS: slice 1; left: slices 2-4')" --repo-path "$R" --base live
taken "a silent WIP over 24 h ago whose branch has commits" "$(at 54 30 'WIP: build started')" --repo-path "$R" --base live
taken "RELEASED, then claimed again, with a branch" "$(at 53 30 'RELEASED: stopped' 2 'CLAIMED idle tick')" --repo-path "$R" --base live
at 53 30 'CLAIMED idle tick' 20 'RELEASED: owner rejected, replan on the branch' | sed 's/"ready-to-code"/"ready-to-plan"/' > "$T/c.json"
issues "$(cat "$T/c.json")" > "$T/c2.json"
out=$(ISSUES="$T/c2.json" run "${FLOW[@]}" --repo-path "$R" --base live); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"#53"* ]] && ok "flow: a released ready-to-plan ticket with a kept branch is planned (#396)" || bad "flow released plan" "rc=$rc out=$out"

# --- decision log -------------------------------------------------------------
L="$T/state/idle-tick-precheck.log"
python3 - "$L" <<'PY' && ok "every run wrote one JSON line (at, decision, reason, session, repo)" || { echo "FAIL decision log"; fail=1; }
import json, sys
rows = [json.loads(x) for x in open(sys.argv[1])]
assert rows and all({"at", "decision", "reason", "session", "repo"} <= set(r) for r in rows), rows[-1]
assert {r["decision"] for r in rows} == {"wake", "skip", "fail"}, {r["decision"] for r in rows}
PY

exit $fail
