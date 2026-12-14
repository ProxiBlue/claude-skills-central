#!/bin/bash
# Test suite for test-run-stop-guard.sh — stub scanner + docker name map + fake
# DDEV project dirs, feed PreToolUse JSON, assert exit code.
# Run: bash test-run-stop-guard.test.sh

HOOK="$(cd "$(dirname "$0")" && pwd)/test-run-stop-guard.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/pps/.ddev" "$TMP/pps/bin/host" "$TMP/nto/.ddev" "$TMP/plain"
echo 'name: pvcpipesupplies' >"$TMP/pps/.ddev/config.yaml"
echo 'name: ntotankM1' >"$TMP/nto/.ddev/config.yaml"
touch "$TMP/pps/bin/host/test-slot-destroy.sh"

cat >"$TMP/runs.json" <<'EOF'
[{"project":"pvcpipesupplies","base":"pvcpipesupplies","slot":"main","container":"ddev-pvcpipesupplies-web","kind":"pkg-test","label":"yarn --silent test:all --slots=t1","pid":11,"elapsed_s":3600,"owner":{"kind":"claude","pid":10,"name":"html-16"}},
 {"project":"pvcpipesupplies-t1","base":"pvcpipesupplies","slot":"t1","container":"ddev-pvcpipesupplies-t1-web","kind":"playwright","label":"slot job 1 (t1 lane)","pid":21,"elapsed_s":1200,"owner":{"kind":"supervisord","pid":20,"name":null}}]
EOF
echo '[]' >"$TMP/none.json"
cat >"$TMP/scanner" <<'EOF'
#!/bin/bash
cat "$STUB_RUNS"
EOF
chmod +x "$TMP/scanner"
printf 'ddev-pvcpipesupplies-web\tpvcpipesupplies\nddev-pvcpipesupplies-t1-web\tpvcpipesupplies-t1\nddev-ntotankM1-web\tntotankM1\nbilling-fpm\t\n' >"$TMP/docker.txt"

t() { # t <expected-exit> <desc> <cwd> <command> [runs-file]
  local expect="$1" desc="$2" cwd="$3" cmd="$4" runs="${5:-$TMP/runs.json}"
  jq -n --arg c "$cmd" --arg d "$cwd" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' \
    | STUB_RUNS="$runs" TEST_RUN_GUARD_SCANNER="$TMP/scanner" TEST_RUN_GUARD_DOCKER_FILE="$TMP/docker.txt" \
      bash "$HOOK" >/dev/null 2>&1
  local got=$?
  if [ "$got" = "$expect" ]; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($desc): expected exit $expect got $got — cwd=$cwd cmd=$cmd"; fi
}

P="$TMP/pps"; N="$TMP/nto"; X="$TMP/plain"

# --- would stop a running test: blocked --------------------------------------
t 2 "ddev stop named"               "$X" "ddev stop pvcpipesupplies"
t 2 "ddev restart cwd project"      "$P" "ddev restart"
t 2 "cd then ddev stop"             "$X" "cd $P && ddev stop"
t 2 "ddev stop --all"               "$X" "ddev stop --all"
t 2 "ddev stop -a"                  "$X" "ddev stop -a"
t 2 "ddev poweroff"                 "$X" "ddev poweroff"
t 2 "command ddev stop slot"        "$X" "command ddev stop pvcpipesupplies-t1"
t 2 "stop slot + redirects + pipe"  "$X" "ddev stop pvcpipesupplies-t1 2>&1 | tail -3"
t 2 "ddev stop cwd + 2>/dev/null"   "$P" "ddev stop 2>/dev/null"
t 2 "timeout wrapper"               "$X" "timeout 180 ddev stop pvcpipesupplies"
t 2 "env prefix"                    "$X" "unset COMPOSE_FILE; COMPOSE_PROJECT_NAME= ddev delete -Oy pvcpipesupplies"
t 2 "--force is Lucas-only"         "$X" "ddev --force stop pvcpipesupplies"
t 2 "docker stop container"         "$X" "docker stop ddev-pvcpipesupplies-t1-web"
t 2 "docker container rm -f"        "$X" "docker container rm -f ddev-pvcpipesupplies-web"
t 2 "docker compose -p down"        "$X" "docker compose -p ddev-pvcpipesupplies-t1 down"
t 2 "slot destroy relative"         "$P" "bash bin/host/test-slot-destroy.sh 1"
t 2 "slot destroy abs tN"           "$X" "bash $P/bin/host/test-slot-destroy.sh t1"
t 2 "slot destroy no arg = all"     "$P" "bin/host/test-slot-destroy.sh"
t 2 "restart docker"                "$X" "sudo systemctl restart docker"
t 2 "reboot"                        "$X" "sudo reboot"
t 2 "shutdown"                      "$X" "shutdown -h now"
t 2 "systemctl poweroff"            "$X" "systemctl poweroff"
t 2 "newline-separated"             "$X" $'echo hi\nddev stop pvcpipesupplies'

# --- nothing running there / not a stop: allowed -----------------------------
t 0 "other project stop"            "$X" "ddev stop ntotankM1"
t 0 "cd other project then stop"    "$X" "cd $N && ddev stop"
t 0 "ddev start"                    "$X" "ddev start pvcpipesupplies"
t 0 "ddev describe"                 "$P" "ddev describe"
t 0 "ddev exec"                     "$P" "ddev exec bin/magento cache:status"
t 0 "docker ps"                     "$X" "docker ps --format '{{.Names}}'"
t 0 "docker stop other"             "$X" "docker stop ddev-ntotankM1-web"
t 0 "docker stop non-ddev"          "$X" "docker stop billing-fpm"
t 0 "slot destroy idle slot"        "$P" "bash bin/host/test-slot-destroy.sh 2"
t 0 "systemctl status docker"       "$X" "systemctl status docker"
t 0 "quoted in commit msg"          "$X" 'git commit -m "reboot + ddev stop pvcpipesupplies notes"'
t 0 "echo quoted"                   "$X" "echo 'ddev poweroff'"
t 0 "grep for word"                 "$X" "grep -rn reboot docs/"
t 0 "heredoc body"                  "$X" $'git commit -F - <<\'EOF\'\nfix: guard\nreboot\nddev poweroff\nEOF'
t 0 "multi-line quoted arg"         "$X" $'git commit -m "first line\nddev stop pvcpipesupplies"'
t 0 "no runs at all"                "$P" "ddev restart" "$TMP/none.json"
t 0 "poweroff, no runs"             "$X" "ddev poweroff" "$TMP/none.json"

# --- non-Bash / missing scanner ----------------------------------------------
jq -n '{tool_name:"Edit", tool_input:{file_path:"x"}}' | bash "$HOOK" >/dev/null 2>&1 \
  && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL (non-Bash tool)"; }
jq -n '{tool_name:"Bash", tool_input:{command:"ddev poweroff"}}' \
  | TEST_RUN_GUARD_SCANNER="$TMP/missing" bash "$HOOK" >/dev/null 2>&1 \
  && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL (missing scanner = no-op)"; }

# --- block message names the run and its owner -------------------------------
MSG=$(jq -n --arg c "ddev stop pvcpipesupplies" '{tool_name:"Bash", tool_input:{command:$c}, cwd:"/"}' \
  | STUB_RUNS="$TMP/runs.json" TEST_RUN_GUARD_SCANNER="$TMP/scanner" TEST_RUN_GUARD_DOCKER_FILE="$TMP/docker.txt" bash "$HOOK" 2>&1 >/dev/null)
if printf '%s' "$MSG" | grep -q 'claude session html-16' && printf '%s' "$MSG" | grep -q 'yarn --silent test:all'; then
  PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL (message content): $MSG"; fi

echo "test-run-stop-guard: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
