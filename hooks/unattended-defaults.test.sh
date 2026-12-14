#!/bin/bash
# Tests for hooks/unattended-defaults.py (unattended sessions answer AskUserQuestion with the defaults, Lucas 2026-12-05).
# Run: bash unattended-defaults.test.sh

DIR="$(cd "$(dirname "$0")" && pwd)"
H="$DIR/unattended-defaults.py"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export PB_UNATTENDED_STATE="$T/state" PB_UNATTENDED_AWAY_MIN=100000 PATH="$T/bin:$PATH"
mkdir -p "$T/bin"; printf '#!/bin/sh\nexit 1\n' > "$T/bin/xprintidle"; chmod +x "$T/bin/xprintidle"   # no desktop idle signal
unset PB_UNATTENDED

ago() { date -u -d "@$(( $(date +%s) - $1 * 60 ))" +%Y-%m-%dT%H:%M:%S.000Z; }
# transcript <file> <minutes since Lucas typed> [extra jsonl lines after it]
transcript() {
  printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"please build it"}}\n' "$(ago "$2")" > "$1"
  shift 2; for l in "$@"; do printf '%s\n' "$l" >> "$T/t.jsonl"; done
}
Q='{"question":"Which layout?","header":"Layout","multiSelect":false,"options":[{"label":"Cards","description":"a"},{"label":"Table (Recommended)","description":"b"}]}'
Q1='{"question":"Which colour?","header":"Colour","multiSelect":false,"options":[{"label":"Blue","description":"a"},{"label":"Red","description":"b"}]}'
QS='{"question":"Delete the old branch?","header":"Cleanup","multiSelect":false,"options":[{"label":"Yes","description":"a"},{"label":"No","description":"b"}]}'
run() { printf '{"tool_name":"AskUserQuestion","session_id":"s1","cwd":"/x","transcript_path":"%s","tool_input":{"questions":[%s]}}' "$1" "$2" | python3 "$H"; }
field() { python3 -c 'import json,sys; s=sys.stdin.read(); d=json.loads(s)["hookSpecificOutput"] if s.strip() else {}; print(eval(sys.argv[1], {}, {"d": d}))' "$1" 2>/dev/null; }

transcript "$T/t.jsonl" 2
ok "tended session (typed 2 min ago): dialog shows" "$(run "$T/t.jsonl" "$Q")" ""

transcript "$T/t.jsonl" 30
ok "untended: allowed"                     "$(run "$T/t.jsonl" "$Q" | field 'd.get("permissionDecision")')" "allow"
ok "untended: recommended option picked"   "$(run "$T/t.jsonl" "$Q" | field 'd["updatedInput"]["answers"]["Which layout?"]')" "Table (Recommended)"
ok "untended: questions echoed back"       "$(run "$T/t.jsonl" "$Q" | field 'len(d["updatedInput"]["questions"])')" "1"
ok "no recommended: first option"          "$(run "$T/t.jsonl" "$Q1" | field 'd["updatedInput"]["answers"]["Which colour?"]')" "Blue"
ok "Claude is told what was picked"        "$(run "$T/t.jsonl" "$Q" | field '"Table (Recommended)" in d["additionalContext"]')" "True"
ok "sensitive question: denied, not answered" "$(run "$T/t.jsonl" "$QS" | field 'd.get("permissionDecision")')" "deny"
ok "sensitive: reason says skip and list"  "$(run "$T/t.jsonl" "$QS" | field '"skip that step" in d["permissionDecisionReason"]')" "True"

# Cross-session messages and task notifications are not Lucas typing.
transcript "$T/t.jsonl" 30 \
  "{\"type\":\"user\",\"timestamp\":\"$(ago 1)\",\"message\":{\"role\":\"user\",\"content\":\"<cross-session-message from=\\\"x\\\">hi</cross-session-message>\"}}" \
  "{\"type\":\"user\",\"timestamp\":\"$(ago 1)\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"ok\"}]}}"
ok "peer message / tool result != typing"  "$(run "$T/t.jsonl" "$Q" | field 'd.get("permissionDecision")')" "allow"

transcript "$T/t.jsonl" 30
ok "PB_UNATTENDED=off: dialog shows"       "$(PB_UNATTENDED=off run "$T/t.jsonl" "$Q")" ""
mkdir -p "$T/state"; touch "$T/state/unattended-off"
ok "unattended-off file: dialog shows"     "$(run "$T/t.jsonl" "$Q")" ""
rm -f "$T/state/unattended-off"
transcript "$T/t.jsonl" 1
ok "PB_UNATTENDED=on: answered even when tended" "$(PB_UNATTENDED=on run "$T/t.jsonl" "$Q" | field 'd.get("permissionDecision")')" "allow"

# Desktop idle counts as away even in a tended session.
printf '#!/bin/sh\necho 1800000\n' > "$T/bin/xprintidle"
ok "desktop idle 30 min: answered"         "$(PB_UNATTENDED_AWAY_MIN=15 run "$T/t.jsonl" "$Q" | field 'd.get("permissionDecision")')" "allow"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/xprintidle"

ok "other tools: untouched"                "$(printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | python3 "$H")" ""
ok "bad stdin: silent"                     "$(echo 'not json' | python3 "$H")" ""
ok "no transcript, no idle: dialog shows"  "$(run "$T/missing.jsonl" "$Q")" ""
ok "decisions logged"                      "$( [ -s "$T/state/unattended-defaults.log" ] && echo yes)" "yes"

echo "unattended-defaults: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
