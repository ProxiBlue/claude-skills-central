#!/bin/bash
# Test suite for scripts/tests-running against a fixture of the real host shape
# (pps main lane owned by a claude session, t1 lane under the slot agent's
# supervisord, pdftovec playwright-mcp that must NOT count).
# Run: bash tests-running.test.sh

DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/tests-running"
FX="$DIR/fixtures"
PASS=0; FAIL=0
export TESTS_RUNNING_PS_FILE="$FX/tests-running.ps.txt"
export TESTS_RUNNING_DOCKER_FILE="$FX/tests-running.docker.txt"
export TESTS_RUNNING_NO_PROC=1

ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

J=$("$S" --json)
ok "two runs (one per lane, workers/browsers/mcp collapsed or excluded)" "$(jq length <<<"$J")" "2"
ok "main root is the outermost runner"  "$(jq -r '.[0].label' <<<"$J")" "yarn --silent test:all --slots=t1"
ok "main project"                       "$(jq -r '.[0].project' <<<"$J")" "pvcpipesupplies"
ok "main slot"                          "$(jq -r '.[0].slot' <<<"$J")" "main"
ok "main owner is a claude session"     "$(jq -r '.[0].owner.kind' <<<"$J")" "claude"
ok "main owner pid"                     "$(jq -r '.[0].owner.pid' <<<"$J")" "2487194"
ok "main elapsed"                       "$(jq -r '.[0].elapsed_s' <<<"$J")" "3269"
ok "t1 project"                         "$(jq -r '.[1].project' <<<"$J")" "pvcpipesupplies-t1"
ok "t1 slot"                            "$(jq -r '.[1].slot' <<<"$J")" "t1"
ok "t1 base"                            "$(jq -r '.[1].base' <<<"$J")" "pvcpipesupplies"
ok "t1 owner is supervisord"            "$(jq -r '.[1].owner.kind' <<<"$J")" "supervisord"
ok "t1 kind"                            "$(jq -r '.[1].kind' <<<"$J")" "playwright"

ok "short line"                         "$("$S" --short)" "pvcpipesupplies main+t1 54m"
ok "project filter"                     "$("$S" --json --project pvcpipesupplies-t1 | jq length)" "1"

"$S" --check --project pdftovec >/dev/null; ok "check idle project exit" "$?" "0"
"$S" --check --project pvcpipesupplies >/dev/null; ok "check busy project exit" "$?" "1"
"$S" --check >/dev/null; ok "check any exit" "$?" "1"

EMPTY=$(mktemp); trap 'rm -f "$EMPTY"' EXIT
ok "idle short is empty" "$(TESTS_RUNNING_PS_FILE="$EMPTY" "$S" --short)" ""
ok "idle table"          "$(TESTS_RUNNING_PS_FILE="$EMPTY" "$S")" "No test runs."

echo "tests-running: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
