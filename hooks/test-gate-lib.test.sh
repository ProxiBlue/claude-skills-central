#!/bin/bash
# Test suite for test-gate-lib.sh's tg_test_families / tg_is_test_command —
# the test-runner-detection logic shared by test-gate.sh and test-evidence.sh.
# Run: bash test-gate-lib.test.sh

HOOKS_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test-gate-lib.sh
. "$HOOKS_DIR/test-gate-lib.sh"

PASS=0; FAIL=0

fam() { # fam <expected-space-separated-families-or-empty> <desc> <command>
  local expect="$1" desc="$2" cmd="$3"
  local got
  got=$(tg_test_families "$cmd" | tr '\n' ' ' | sed 's/ $//')
  if [ "$got" = "$expect" ]; then
    PASS=$((PASS+1))
  else
    FAIL=$((FAIL+1)); echo "FAIL ($desc): expected [$expect] got [$got] — cmd: $cmd"
  fi
}

# --- bare binaries (unchanged baseline behavior) ------------------------------
fam "unit" "bare phpunit"              "vendor/bin/phpunit -c phpunit.xml"
fam "unit" "bare paratest"             "vendor/bin/paratest"
fam "e2e"  "playwright test"           "npx playwright test"
fam ""     "non-test command"          "echo hello"

# --- 2026-09-07 fix: .phar-distributed runners --------------------------------
# ntotankM1 ships tests via a committed phar (dev/phpunit.phar) — reported
# via pb-chatroom thread 28d90a37: real invocation from that project's
# testing.md permanently failed detection and blocked every commit despite
# a genuinely green suite.
fam "unit" "phpunit.phar via php wrapper (reported command)" \
  "php dev/phpunit.phar -c dev/phpunit.xml.dist --testsuite Unit"
fam "unit" "bare phpunit.phar, no wrapper"    "dev/phpunit.phar -c phpunit.xml"
fam "unit" "paratest.phar via php wrapper"    "php vendor/bin/paratest.phar"
fam "unit" "pest.phar via php wrapper"        "php pest.phar"
fam "unit" "infection.phar via php wrapper"   "php infection.phar"
# A .phar that happens to share a directory with test runners but isn't one
# must NOT be swept in by a careless glob-style fix.
fam ""     "non-test phar is not swept in"    "php box.phar compile"

# --- chained commands still yield distinct families per segment --------------
fam "e2e unit" "phpunit.phar && playwright test (sort -u orders alphabetically)" \
  "php dev/phpunit.phar --testsuite Unit && npx playwright test"


fam "unit" "node --test glob is a unit run" 'node --test app/code/X/Test/Js/*.test.js'
fam "" "node script is not a test run" 'node scripts/build.js'
fam "" "heredoc body is not a command" $'python3 - <<\'EOF\'\nnode --test x\nvendor/bin/phpunit\nEOF'
fam "unit" "runner after heredoc still counts" $'cat <<EOF > f\nhi\nEOF\nvendor/bin/phpunit'

fam "" "quoted pipe is not a runner (pgrep probe)" "pgrep -af 'playwright|phpunit|paratest' | grep -v pgrep"
fam "unit" "filter regex with pipe stays one segment" 'vendor/bin/phpunit --filter "Up|ProxiBlue"'
fam "e2e" "quoted grep title with ; and |" "npx playwright test a.spec.ts -g 'x; y | z'"

# --- timeout / env prefixes (2026-10-13, chat 30d3e781) ------------------------
fam "unit" "timeout prefix"                    "timeout 580 vendor/bin/phpunit -c dev/tests/unit/phpunit.xml.dist"
fam "e2e"  "timeout with -k and flags"         "timeout -k 10 --preserve-status 5m npx playwright test a.spec.ts"
fam "e2e"  "env prefix chain"                  "env NODE_TLS_REJECT_UNAUTHORIZED=0 APP_NAME=pps npx playwright test"
fam ""     "timeout grep is not a run"         "timeout 5 grep -rn phpunit ."

# --- Python runners (2026-10-08) ---------------------------------------------
fam "unit" "bare pytest"                       "pytest -q tests/"
fam "unit" "venv pytest path"                  ".venv/bin/pytest tests/test_bar.py"
fam "unit" "python -m pytest"                  "python -m pytest -x"
fam "unit" "python3.12 -m pytest"              "python3.12 -m pytest"
fam "unit" "uv run pytest"                     "uv run pytest -q"
fam "unit" "uv run --frozen pytest"            "uv run --frozen pytest"
fam "unit" "poetry run pytest"                 "poetry run pytest"
fam "unit" "uv run python -m pytest"           "uv run python -m pytest tests"
fam ""     "uv sync is not a test run"         "uv sync"
fam ""     "python script is not a test run"   "python scripts/build.py"
fam ""     "grep for pytest is not a run"      "grep -rn pytest pyproject.toml"

# --- container runners: docker / compose / podman (2026-12-14, billing) -------
# Projects with no host PHP run phpunit in a throwaway container from the app
# image (billing .claude/testing.md). Unrecognised, so a green suite recorded
# NOTHING and the gate blocked the plan commit. Exit status passes through
# `docker run` / `exec` / `compose run|exec`; detached runs must not count.
BILLING_RUN='docker run --rm -u "$(id -u):$(id -g)" -w /var/www/html -v /home/x/billing-books:/var/www/html billing-billing-fpm vendor/bin/phpunit'
fam "unit" "docker run throwaway container (billing full suite)" "$BILLING_RUN"
fam "unit" "docker run targeted test file" "$BILLING_RUN tests/Unit/Books/Import/OpeningBalanceImporterTest.php"
fam "unit" "timeout wrapping docker run"   "timeout 590 $BILLING_RUN"
fam "unit" "docker exec into a container"  "docker exec -w /var/www/html -e APP_ENV=test billing-fpm vendor/bin/phpunit --filter Foo"
fam "unit" "docker exec --user=X form"     "docker exec --user=1000 -it app php vendor/bin/phpunit"
fam "unit" "docker compose exec -T"        "docker compose exec -T web vendor/bin/phpunit"
fam "unit" "docker compose -f FILE run"    "docker compose -f docker-compose.test.yml run --rm app pytest -q"
fam "unit" "docker-compose run"            "docker-compose run --rm --no-deps app vendor/bin/phpunit"
fam "unit" "podman run"                    "podman run --rm -v .:/app -w /app img npx vitest run"
fam ""     "docker run -d is detached: exit status is not the tests'" "docker run -d --rm img vendor/bin/phpunit"
fam ""     "docker run --detach"           "docker run --rm --detach img vendor/bin/phpunit"
fam ""     "docker run -itd cluster"       "docker run -itd img vendor/bin/phpunit"
fam ""     "docker exec -d"                "docker exec -d app vendor/bin/phpunit"
fam ""     "docker build is not a run"     "docker build -t phpunit ."
fam ""     "docker logs of a container named phpunit" "docker logs phpunit"
fam ""     "image named phpunit, no command" "docker run --rm phpunit"
fam ""     "phpunit as an argument, not the command" "docker run --rm img echo phpunit"
fam ""     "docker ps grep"                "docker ps | grep phpunit"

scope() { # scope <expected> <desc> <segment>
  local got; got=$(tg_segment_scope "$SCOPE_ROOT" "" "$3")
  if [ "$got" = "$1" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (scope: $2): expected [$1] got [$got]"; fi
}
# The root has `docker/` and `php/` dirs (billing has docker/nginx): wrapper
# words before the runner must never read as a directory target.
SCOPE_ROOT=$(mktemp -d); mkdir -p "$SCOPE_ROOT/tests/Unit" "$SCOPE_ROOT/docker" "$SCOPE_ROOT/php"
scope broad    "docker run full suite is broad"        "$BILLING_RUN"
scope broad    "php wrapper word is not a dir target"  "XDEBUG_MODE=off php vendor/bin/phpunit"
scope targeted "dir after the runner still targets"    "php vendor/bin/phpunit tests/Unit"
scope targeted "docker run with a test file is targeted" "$BILLING_RUN tests/Unit/FooTest.php"
scope targeted "docker run with a test dir is targeted"  "$BILLING_RUN tests/Unit"
rm -rf "$SCOPE_ROOT"

kind() { # kind <expected> <desc> <fn> <arg>
  local got; got=$("$3" "$4")
  if [ "$got" = "$1" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($2): expected [$1] got [$got]"; fi
}
kind py    "test_*.py kind"        tg_test_kind "tests/unit/test_bar.py"
kind py    "*_test.py kind"        tg_test_kind "pkg/bar_test.py"
kind other "conftest is support"   tg_test_kind "tests/conftest.py"
kind php   "FooTest.php kind"      tg_test_kind "Test/Unit/FooTest.php"
kind py    "pytest segment kind"   tg_segment_kind "uv run pytest tests"
kind php   "phpunit segment kind"  tg_segment_kind "vendor/bin/phpunit -c x"
tp() { if tg_is_test_path "$2"; then g=0; else g=1; fi; if [ "$g" = "$1" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (is_test_path $2): expected $1"; fi; }
tp 0 "test_bar.py"; tp 0 "pkg/bar_test.py"; tp 0 "conftest.py"; tp 1 "src/pkg/bar.py"; tp 0 "tests/FooTest.php"; tp 1 "src/Foo.php"

echo "test-gate-lib tests: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
