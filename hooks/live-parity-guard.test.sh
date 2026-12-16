#!/bin/bash
# Test suite for live-parity-guard.sh — feed PreToolUse JSON, assert exit.
# Run: bash live-parity-guard.test.sh   (exit 0 = all green)

HOOK="$(cd "$(dirname "$0")" && pwd)/live-parity-guard.sh"
PASS=0; FAIL=0
unset CLAUDE_LIVE_PARITY_EDIT_ALLOWED

check() {
  local expect="$1" desc="$2" json="$3" got
  printf '%s' "$json" | bash "$HOOK" >/dev/null 2>&1
  got=$?
  if [ "$got" = "$expect" ]; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($desc): expected $expect got $got"; fi
}

b() { check "$1" "$2" "$(jq -n --arg c "$3" --arg d "$CWD" '{tool_name:"Bash", cwd:$d, tool_input:{command:$c}}')"; }
edit() { check "$1" "$2" "$(jq -n --arg f "$3" --arg o "$4" --arg n "$5" '{tool_name:"Edit", tool_input:{file_path:$f, old_string:$o, new_string:$n}}')"; }
write() { check "$1" "$2" "$(jq -n --arg f "$3" --arg c "$4" '{tool_name:"Write", tool_input:{file_path:$f, content:$c}}')"; }
mcp() { check "$1" "$2" "$(jq -n --arg q "$3" --arg d "$CWD" '{tool_name:"mcp__database__execute_query", cwd:$d, tool_input:{query:$q}}')"; }

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
git -c init.defaultBranch=main init -q "$TMP" 2>/dev/null
mkdir -p "$TMP/app/etc" "$TMP/.claude"
CWD="$TMP"

ENV="$TMP/app/etc/env.php"
cat > "$ENV" <<'PHP'
<?php
return [
    'session' => ['save' => 'redis'],
    'cache' => ['frontend' => ['default' => ['backend' => 'Magento\\Framework\\Cache\\Backend\\Redis']]],
    'system' => ['default' => [
        'payment' => ['checkmo' => ['active' => '1']],
        'web' => ['unsecure' => ['base_url' => 'https://x/']]
    ]]
];
PHP

# --- no baseline: guard is a no-op ------------------------------------------
edit 0 "no baseline, session swap passes" "$ENV" "'save' => 'redis'" "'save' => 'files'"
b 0 "no baseline, config:set passes" "bin/magento config:set payment/checkmo/active 0"

# --- baseline (synthetic, owner-verified values from live) -------------------
cat > "$TMP/.claude/live-parity.json" <<'JSON'
{
  "note": "Values copied from live by the owner. Agents never edit this file.",
  "paths": {
    "session/save": "redis",
    "cache/frontend/default/backend": "Magento\\Framework\\Cache\\Backend\\Redis",
    "payment/checkmo/active": "1",
    "payment/braintree/active": "1"
  }
}
JSON

# Edit / Write env files
edit 2 "session drift to files"     "$ENV" "'save' => 'redis'" "'save' => 'files'"
edit 2 "cache backend drift"        "$ENV" "'backend' => 'Magento\\\\Framework\\\\Cache\\\\Backend\\\\Redis'" "'backend' => 'Cm_Cache_Backend_File'"
edit 2 "payment method toggled off" "$ENV" "'active' => '1'" "'active' => '0'"
edit 2 "payment override removed"   "$ENV" "'checkmo' => ['active' => '1']" "'checkmo' => []"
edit 0 "unrelated edit"             "$ENV" "https://x/" "https://y/"
edit 0 "add live value for a listed path" "$ENV" "'checkmo' => ['active' => '1']" "'checkmo' => ['active' => '1'], 'braintree' => ['active' => '1']"
edit 2 "add non-live value for a listed path" "$ENV" "'checkmo' => ['active' => '1']" "'checkmo' => ['active' => '1'], 'braintree' => ['active' => '0']"
write 2 "rewrite drops session"     "$ENV" "<?php return ['system' => ['default' => ['payment' => ['checkmo' => ['active' => '1']]]]];"
edit 0 "boolean spelling of live"   "$ENV" "'active' => '1'" "'active' => true"

# Already off-live file: fixing it passes, unrelated edits pass.
OFF="$TMP/app/etc/env.dev.php"
printf '%s\n' "<?php return ['session' => ['save' => 'files'], 'x' => 'a'];" > "$OFF"
edit 0 "fix drift back to live"     "$OFF" "'save' => 'files'" "'save' => 'redis'"
edit 0 "unrelated edit, already off" "$OFF" "'x' => 'a'" "'x' => 'b'"
edit 2 "drift to another non-live"  "$OFF" "'save' => 'files'" "'save' => 'db'"

# Bash: magento config commands
b 2 "config:set payment off"        "bin/magento config:set payment/checkmo/active 0"
b 2 "ddev config:set payment off"   "ddev magento config:set payment/braintree/active 0"
b 2 "config:set with scope flag"    "bin/magento config:set --scope=default payment/checkmo/active 0 --lock-env"
b 2 "config:delete listed path"     "bin/magento config:delete payment/checkmo/active"
b 2 "n98 store set"                 "n98-magerun2 config:store:set payment/checkmo/active 0"
b 0 "config:set live value"         "bin/magento config:set payment/checkmo/active 1"
b 0 "config:set unlisted"           "bin/magento config:set web/x/y 0"
b 0 "config:show listed"            "bin/magento config:show payment/checkmo/active"
b 0 "grep words"                    "grep -rn 'config:set payment/checkmo/active 0' docs/"
b 2 "setup:config:set session"      "bin/magento setup:config:set --session-save=files"
b 0 "setup:config:set session live" "bin/magento setup:config:set --session-save=redis"
b 2 "setup:config:set cache"        "bin/magento setup:config:set --cache-backend=file"

# SQL
b 2 "mysql update listed"   "mysql db -e \"UPDATE core_config_data SET value='0' WHERE path='payment/checkmo/active'\""
b 2 "mysql delete listed"   "mysql db -e \"DELETE FROM core_config_data WHERE path='payment/checkmo/active'\""
b 0 "mysql update live"     "mysql db -e \"UPDATE core_config_data SET value='1' WHERE path='payment/checkmo/active'\""
b 0 "mysql select"          "mysql db -e \"SELECT * FROM core_config_data WHERE path='payment/checkmo/active'\""
mcp 2 "mcp update listed"   "UPDATE core_config_data SET value = 0 WHERE path = 'payment/braintree/active'"
mcp 0 "mcp unlisted"        "UPDATE core_config_data SET value = 0 WHERE path = 'web/x/y'"

# The baseline itself: agents may create it, never change it.
write 2 "agent rewrites baseline" "$TMP/.claude/live-parity.json" '{"paths":{}}'
edit 2 "agent edits baseline"     "$TMP/.claude/live-parity.json" '"payment/checkmo/active": "1"' '"payment/checkmo/active": "0"'
b 2 "shell write to baseline"     "echo '{}' > .claude/live-parity.json"
NEWP=$(mktemp -d); git -c init.defaultBranch=main init -q "$NEWP"; mkdir -p "$NEWP/.claude"
write 0 "agent creates first baseline" "$NEWP/.claude/live-parity.json" '{"paths":{"session/save":"redis"}}'
rm -rf "$NEWP"
jq -n --arg f "$TMP/.claude/live-parity.json" '{tool_name:"Write", tool_input:{file_path:$f, content:"{}"}}' \
  | CLAUDE_LIVE_PARITY_EDIT_ALLOWED=1 bash "$HOOK" >/dev/null 2>&1
[ $? = 0 ] && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL: owner escape should allow baseline edit"; }

# Opt-out
printf 'live-parity-guard\n' > "$TMP/.claude/rules-disable"
edit 0 "opt-out disarms" "$ENV" "'save' => 'redis'" "'save' => 'files'"
rm -f "$TMP/.claude/rules-disable"

# Fails soft
echo '' | bash "$HOOK" >/dev/null 2>&1
[ $? = 0 ] && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL: empty input should no-op"; }
echo 'not json' | bash "$HOOK" >/dev/null 2>&1
[ $? = 0 ] && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL: garbage input should no-op"; }
printf 'not json' > "$TMP/.claude/live-parity.json"
edit 0 "broken baseline = no-op" "$ENV" "'save' => 'redis'" "'save' => 'files'"

echo "live-parity-guard: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
