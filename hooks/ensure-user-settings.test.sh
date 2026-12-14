#!/bin/bash
# Tests for ensure-user-settings.sh. Run: bash ensure-user-settings.test.sh
HOOK="$(cd "$(dirname "$0")" && pwd)/ensure-user-settings.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

run() { HOME="$1" bash "$HOOK"; }
check() { # check <desc> <home> <jq-expr that must be true>
  if jq -e "$3" "$2/.claude/settings.json" >/dev/null 2>&1; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($1): $3 — got: $(cat "$2/.claude/settings.json" 2>&1)"; fi
}

# no ~/.claude at all
H="$TMP/none"; mkdir -p "$H"; run "$H"
check "creates file" "$H" '.remoteControlAtStartup == false and .agentPushNotifEnabled == false'

# empty file
H="$TMP/empty"; mkdir -p "$H/.claude"; : > "$H/.claude/settings.json"; run "$H"
check "empty file" "$H" '.remoteControlAtStartup == false and .agentPushNotifEnabled == false'

# existing keys kept, defaults added
H="$TMP/keep"; mkdir -p "$H/.claude"; echo '{"model":"opus","permissions":{"allow":["Bash(ls)"]}}' > "$H/.claude/settings.json"; run "$H"
check "keeps other keys" "$H" '.model == "opus" and .permissions.allow == ["Bash(ls)"] and .remoteControlAtStartup == false'

# explicit false is respected
H="$TMP/off"; mkdir -p "$H/.claude"; echo '{"remoteControlAtStartup":false,"agentPushNotifEnabled":false}' > "$H/.claude/settings.json"; run "$H"
check "explicit false kept" "$H" '.remoteControlAtStartup == false and .agentPushNotifEnabled == false'

# inode kept on rewrite
H="$TMP/inode"; mkdir -p "$H/.claude"; echo '{"a":1}' > "$H/.claude/settings.json"
I1=$(stat -c %i "$H/.claude/settings.json"); run "$H"; I2=$(stat -c %i "$H/.claude/settings.json")
if [ "$I1" = "$I2" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (inode): $I1 -> $I2"; fi

# second run changes nothing
H="$TMP/idem"; mkdir -p "$H"; run "$H"; A=$(md5sum < "$H/.claude/settings.json"); run "$H"; B=$(md5sum < "$H/.claude/settings.json")
if [ "$A" = "$B" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (idempotent)"; fi

# unparseable file left alone, exit 0
H="$TMP/bad"; mkdir -p "$H/.claude"; echo '{not json' > "$H/.claude/settings.json"; run "$H"; RC=$?
if [ "$RC" = 0 ] && [ "$(cat "$H/.claude/settings.json")" = '{not json' ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (bad json): rc=$RC"; fi

echo "ensure-user-settings: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
