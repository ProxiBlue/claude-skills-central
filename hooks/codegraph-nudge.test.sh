#!/bin/bash
# Tests for codegraph-nudge.py. Run: bash codegraph-nudge.test.sh
HOOK="$(cd "$(dirname "$0")" && pwd)/codegraph-nudge.py"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/proj"; mkdir -p "$ROOT/.ddev/pb-codegraph" "$ROOT/app/code/Acme/Foo" "$TMP/plain"
echo '{}' > "$ROOT/.ddev/pb-codegraph/registry.json"
export CODEGRAPH_NUDGE_STATE="$TMP/state"


# run <cwd> <tool> <tool_input-json> [session]  -> hook stdout
run() {

  jq -nc --arg cwd "$1" --arg t "$2" --argjson i "$3" --arg s "${4:-s$RANDOM$RANDOM}" \
    '{session_id:$s, cwd:$cwd, tool_name:$t, tool_input:$i}' | python3 "$HOOK"
}
bash_in() { jq -nc --arg c "$1" '{command:$c}'; }
expect() { # expect <desc> <nudge|silent> <output> [substring]
  local got=silent; [ -n "$3" ] && got=nudge
  local txt; txt=$(printf '%s' "$3" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
  if [ "$got" = "$2" ] && { [ -z "$4" ] || printf '%s' "$txt" | grep -qF -- "$4"; }; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($1): want $2${4:+ containing [$4]}, got: ${3:-<silent>}"; fi
}

# --- nudges -----------------------------------------------------------------
expect "grep -rn class name" nudge "$(run "$ROOT" Bash "$(bash_in 'grep -rn "ScraperRunner" app/code/ItTools --include=*.php')")" 'find_symbol {"name":"ScraperRunner"}'
expect "event name -> observers_of_event" nudge "$(run "$ROOT" Bash "$(bash_in 'grep -rn "catalog_product_save" app/code/*/etc/events.xml')")" 'observers_of_event'
expect "class X prefix" nudge "$(run "$ROOT" Bash "$(bash_in "grep -rn 'class FinalizeToken' vendor/loki-checkout/magento2-core/")")" 'FinalizeToken'
expect "rg, no path = repo root" nudge "$(run "$ROOT" Bash "$(bash_in 'rg -n afterPlaceOrder')")" 'callers_of'
expect "git grep" nudge "$(run "$ROOT" Bash "$(bash_in 'git grep -n GuestCustomerSessionProvider')")" 'GuestCustomerSessionProvider'
expect "cd && grep, alternation" nudge "$(run "$ROOT" Bash "$(bash_in 'cd /var/www/html && grep -rln "ScraperRunner\|ScraperQueue" app/code 2>/dev/null | head')")" 'ScraperQueue'
expect "FQCN" nudge "$(run "$ROOT" Bash "$(bash_in 'grep -rn "Magento\\\\Sales\\\\Model\\\\Order" app/code')")" 'Magento\Sales\Model\Order'
expect "Class::method" nudge "$(run "$ROOT" Bash "$(bash_in 'grep -rn "OrderRepository::save" app/code')")" 'context'
expect "Grep tool, code path" nudge "$(run "$ROOT" Grep '{"pattern":"ShippingRateBinder","path":"app/code"}')" 'ShippingRateBinder'
expect "Grep tool, no path" nudge "$(run "$ROOT" Grep '{"pattern":"ShippingRateBinder"}')" 'ShippingRateBinder'
expect "from subdir, relative path" nudge "$(run "$ROOT/app/code" Bash "$(bash_in 'grep -rn ScraperRunner Acme')")" 'ScraperRunner'

# --- silent -----------------------------------------------------------------
expect "plain text search" silent "$(run "$ROOT" Bash "$(bash_in 'grep -rln "Shipping rates are still being calculated" app/code --include=*.php')")"
expect "regex search" silent "$(run "$ROOT" Bash "$(bash_in 'grep -rnE "get[A-Z]\w+Data" app/code')")"
expect "templates only" silent "$(run "$ROOT" Bash "$(bash_in 'grep -rn "cartId" vendor/hyva-themes/magento2-default-theme --include=*.phtml')")"
expect "short name" silent "$(run "$ROOT" Bash "$(bash_in "grep -rn 'function __(' vendor/mage-os/framework/Phrase/")")"
expect "lowercase word" silent "$(run "$ROOT" Bash "$(bash_in 'grep -rn login_redirect app/code')")"
expect "not recursive (pipe filter)" silent "$(run "$ROOT" Bash "$(bash_in 'git show HEAD:app/code/A.php | grep -n ScraperRunner')")"
expect "non-code path" silent "$(run "$ROOT" Bash "$(bash_in 'grep -rn ScraperRunner var/log')")"
expect "Grep tool, log path" silent "$(run "$ROOT" Grep '{"pattern":"ScraperRunner","path":"var/log"}')"
expect "project not wired" silent "$(run "$TMP/plain" Bash "$(bash_in 'grep -rn ScraperRunner app/code')")"
expect "other tool" silent "$(run "$ROOT" Read '{"file_path":"app/code/A.php"}')"
expect "unbalanced quote" silent "$(run "$ROOT" Bash "$(bash_in "grep -rn 'ScraperRunner app/code")")"

# --- cap: 3 per session -----------------------------------------------------
C='grep -rn ScraperRunner app/code'
for i in 1 2 3; do run "$ROOT" Bash "$(bash_in "$C")" cap >/dev/null; done
expect "4th nudge in a session" silent "$(run "$ROOT" Bash "$(bash_in "$C")" cap)"
expect "other session unaffected" nudge "$(run "$ROOT" Bash "$(bash_in "$C")" cap2)"

# --- quiet after a pb-codegraph call ----------------------------------------
expect "codegraph call itself" silent "$(run "$ROOT" mcp__pb-codegraph__find_symbol '{"name":"X"}' quiet)"
expect "grep right after a graph query" silent "$(run "$ROOT" Bash "$(bash_in "$C")" quiet)"
touch -d '-31 minutes' "$CODEGRAPH_NUDGE_STATE/quiet.oriented"
expect "grep 31 min after the graph query" nudge "$(run "$ROOT" Bash "$(bash_in "$C")" quiet)"

# --- opt-out ----------------------------------------------------------------
mkdir -p "$ROOT/.claude"; echo codegraph-nudge > "$ROOT/.claude/rules-disable"
expect "rules-disable opt-out" silent "$(run "$ROOT" Bash "$(bash_in "$C")")"
rm "$ROOT/.claude/rules-disable"

# --- output shape + robustness ----------------------------------------------
OUT=$(run "$ROOT" Bash "$(bash_in "$C")")
if printf '%s' "$OUT" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and (.hookSpecificOutput.additionalContext | length > 50) and (.hookSpecificOutput | has("permissionDecision") | not)' >/dev/null; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (shape): $OUT"; fi
OUT=$(printf 'not json' | python3 "$HOOK"; echo "rc=$?")
if [ "$OUT" = "rc=0" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (bad input): $OUT"; fi

echo "codegraph-nudge: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
