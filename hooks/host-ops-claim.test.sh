#!/bin/bash
# Tests for hooks/host-ops-claim.py (keep one live host session named host-ops, Lucas 2026-11-27).
# Run: bash host-ops-claim.test.sh

DIR="$(cd "$(dirname "$0")" && pwd)"
H="$DIR/host-ops-claim.py"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REG="$T/sessions"; mkdir -p "$REG" "$T/home/workspace/shop"
export CLAUDE_SESSION_NAME_REGISTRY="$REG" CLAUDE_SESSION_NAME_HOME="$T/home" CLAUDE_SESSION_NAME_ALIVE=all \
       CLAUDE_SESSION_NAME_CONTAINER=0 HOST_OPS_CLAIM_LOCK="$T/claim.json" HOST_OPS_CLAIM_NOW=1000
# reg <pid> <sessionId> <name> <nameSource> <cwd>
reg() { printf '{"pid":%s,"sessionId":"%s","name":"%s","nameSource":"%s","cwd":"%s","pidDomain":"linux:x:pid:[1]"}\n' "$1" "$2" "$3" "$4" "$5" > "$REG/$1.json"; }
run() { printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","prompt":"x"}' "$1" | python3 "$H"; }
title() { run "$1" | python3 -c 'import json,sys; s=sys.stdin.read(); print(json.loads(s)["hookSpecificOutput"]["sessionTitle"] if s.strip() else "")'; }
reset() { rm -f "$REG"/*.json "$T/claim.json"; }

reg 1 s1 billing-4e derived "$T/home/workspace/shop"
ok "derived name claims when none live"   "$(title s1)" "host-ops"
reset; reg 1 s1 host-shop user "$T/home/workspace/shop"
ok "namer host- name claims"              "$(title s1)" "host-ops"
reset; reg 1 s1 "craftready coders" user "$T/home/workspace/shop"
ok "Lucas's own name is left alone"       "$(title s1)" ""
reset; reg 1 s1 host-home user "$T/home"
ok "~ never claims"                       "$(title s1)" ""
reset; reg 1 s1 billing-4e derived "$T/home/workspace/shop"; reg 2 s2 host-ops hook "$T/home/workspace"
ok "host-ops live: no claim"              "$(title s1)" ""
reset; reg 1 s1 billing-4e derived "$T/home/workspace/shop"
ok "container never claims"               "$(CLAUDE_SESSION_NAME_CONTAINER=1 title s1)" ""
ok "unregistered session: no claim"       "$(title nope)" ""
# Second account (scripts/claude-pro): never host-ops; its role is pro-claude (Lucas 2026-12-08).
pro() { CLAUDE_SESSION_NAME_PREFIX=pro title "$@"; }
reset; reg 1 s1 pro-workspace user "$T/home/workspace"
ok "pro- name never takes host-ops"       "$(title s1)" ""
ok "pro claims pro-claude"                "$(pro s1)" "pro-claude"
reset; reg 1 s1 pro-workspace user "$T/home/workspace"; reg 2 s2 pro-claude user "$T/home/workspace"
ok "pro-claude live: no claim"            "$(pro s1)" ""
reset; reg 1 s1 pro-home user "$T/home"
ok "pro in ~ never claims"                "$(pro s1)" ""
reset; reg 1 s1 research user "$T/home/workspace"
ok "Lucas-named pro session left alone"   "$(pro s1)" ""
reset; reg 1 s1 host-shop user "$T/home/workspace/shop"; reg 2 s2 host-ops hook "$T/home/workspace"
ok "host session never takes pro-claude"  "$(title s1)" ""
reset; reg 1 s1 lab-workspace user "$T/home/workspace"
ok "prefix without a role never claims"   "$(CLAUDE_SESSION_NAME_PREFIX=lab title s1)" ""
reset; reg 1 s1 pro-workspace user "$T/home/workspace"
ok "pro context names the rule"           "$(CLAUDE_SESSION_NAME_PREFIX=pro run s1 | python3 -c 'import json,sys; print("pro-offload.md" in json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])')" "True"
# One claim file per role: a fresh pro-claude claim does not hold off a host-ops claim.
reset; rm -f "$T"/*-claim.json; reg 1 s1 pro-workspace user "$T/home/workspace"; reg 2 s2 host-shop user "$T/home/workspace/shop"
ok "pro claim, own lock file"             "$(HOST_OPS_CLAIM_LOCK= pro s1)" "pro-claude"
ok "host-ops claim not held off by it"    "$(HOST_OPS_CLAIM_LOCK= HOST_OPS_CLAIM_NOW=1010 title s2)" "host-ops"
ok "two lock files"                       "$(ls "$T" | grep -c -- '-claim.json')" "2"
reset; reg 1 s1 billing-4e derived "$T/home/workspace/shop"
ok "bad stdin: silent"                    "$(echo 'not json' | python3 "$H")" ""

# Race: a second session inside the claim window backs off; after it, it may claim.
reset; reg 1 s1 billing-4e derived "$T/home/workspace/shop"; reg 2 s2 workspace-b7 derived "$T/home/workspace"
ok "first claimer wins"                   "$(title s1)" "host-ops"
ok "second within window backs off"       "$(HOST_OPS_CLAIM_NOW=1060 title s2)" ""
ok "same session may re-claim"            "$(HOST_OPS_CLAIM_NOW=1060 title s1)" "host-ops"
ok "second after window may claim"        "$(HOST_OPS_CLAIM_NOW=1200 title s2)" "host-ops"

# Output shape: valid JSON with a systemMessage for Lucas.
reset; reg 1 s1 billing-4e derived "$T/home/workspace/shop"
ok "systemMessage present"                "$(run s1 | python3 -c 'import json,sys; print("systemMessage" in json.load(sys.stdin))')" "True"
ok "event name"                           "$(run s1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["hookEventName"])')" "UserPromptSubmit"

echo "host-ops-claim: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
