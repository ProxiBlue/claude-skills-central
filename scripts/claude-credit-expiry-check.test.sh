#!/usr/bin/env bash
# Tests for claude-credit-expiry-check.sh. Run: scripts/claude-credit-expiry-check.test.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$HERE/claude-credit-expiry-check.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/credit-expiry-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export TZ=Australia/Perth
NOW=$(date -d '2026-11-27 12:00' +%s)
PASS=0; FAIL=0

t() { # t <name> <expected-rc> <must-match-regex|''> <must-not-match|''> -- args...
  local name="$1" want="$2" must="$3" mustnot="$4"; shift 5
  local out rc
  out=$(CREDIT_NOW="$NOW" CLAUDE_CREDITS_FILE="$F" bash "$SUT" "$@" 2>&1); rc=$?
  if [ "$rc" -eq "$want" ] && { [ -z "$must" ] || grep -qE -- "$must" <<<"$out"; } \
     && { [ -z "$mustnot" ] || ! grep -qE -- "$mustnot" <<<"$out"; }; then
    PASS=$((PASS+1)); echo "ok   - $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL - $name (rc=$rc)"; sed 's/^/       /' <<<"$out"
  fi
}

F="$WORK/none.json"
t "no file: line silent" 0 '' '.' -- --line
t "no file: notify says so" 0 'no grants recorded' '' -- --notify

F="$WORK/g.json"
cat > "$F" <<'EOF'
[
 {"id":"soon","where":"console","label":"Build week promo","amount":50,"currency":"USD","remaining":42.5,"expires_at":"2026-12-02","status":"active"},
 {"id":"later","where":"console","label":"Startup credit","amount":100,"currency":"USD","expires_at":"2027-02-01","status":"active"},
 {"id":"gone","where":"console","label":"Old","amount":20,"currency":"USD","expires_at":"2026-11-20","status":"active"},
 {"id":"spent","where":"console","label":"Spent","amount":10,"currency":"USD","expires_at":"2026-11-29","status":"used"},
 {"id":"empty","where":"claude.ai","label":"Zero","amount":10,"currency":"AUD","remaining":0,"expires_at":"2026-11-28","status":"active"}
]
EOF
t "line warns for the one within 7 days" 0 '^⚠ 42.5 USD credit exp 2 Dec$' '' -- --line
t "notify lists it with days left" 0 'EXPIRING: 42.5 USD console credit \(Build week promo\) expires Wed 2 Dec, in 5 days' 'Startup|Old|Spent|Zero' -- --notify
t "notify gives the use hint" 0 'apply_focus_panel.py' '' -- --notify
t "startup emits hook JSON" 0 '"hookEventName": "SessionStart"' '' -- --startup
t "list shows active grants only" 0 'later  100 USD console credit \(Startup credit\)' 'spent|empty|gone ' -- --list

CREDIT_WARN_DAYS=3 t "warn window respected" 0 '' '.' -- --line

cat > "$F" <<'EOF'
[{"id":"a","where":"console","amount":5,"currency":"USD","expires_at":"2026-11-30","status":"active"},
 {"id":"b","where":"console","amount":7,"currency":"USD","expires_at":"2026-11-28","status":"active"}]
EOF
t "two expiring: count + earliest" 0 '^⚠ 2 credits expiring · first 28 Nov$' '' -- --line

F="$WORK/new.json"
t "add a grant" 0 'added g[0-9]+: 25 USD \(console\) expires 2026-12-01' '' -- --add --amount 25 --expires 2026-12-01 --label "Test"
t "added grant warns" 0 '^⚠ 25 USD credit exp 1 Dec$' '' -- --line
id=$(jq -r '.[0].id' "$F")
t "mark used" 0 "marked $id used" '' -- --used "$id"
t "used grant silent" 0 '' '.' -- --line
t "add needs amount+expires" 2 'needs --amount and --expires' '' -- --add --amount 5
t "bad date refused" 2 'bad --expires date' '' -- --add --amount 5 --expires notadate

echo; echo "credit-expiry tests: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
