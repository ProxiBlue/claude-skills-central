#!/bin/bash
# Test suite for host-takeover-guard.py — fake workspace with container projects, a host-owned
# repo, a plain repo and an out-of-tree worktree; feed PreToolUse JSON, assert exit code.
# Run: bash host-takeover-guard.test.sh

HOOK="$(cd "$(dirname "$0")" && pwd)/host-takeover-guard.py"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
WS="$TMP/ws"
G() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

mkproj() { # mkproj <dir> <ddev-name>
  mkdir -p "$1/.ddev/commands/web"
  printf '#!/bin/bash\n' >"$1/.ddev/commands/web/claude"
  printf 'name: %s\ntype: php\n' "$2" >"$1/.ddev/config.yaml"
  G init "$1"; G -C "$1" add -A; G -C "$1" commit -m init
}
mkproj "$WS/proja" proja
mkproj "$WS/client/projb" projb-shop
mkproj "$WS/client/projb-extra" projb-extra
mkproj "$WS/hostowned" hostowned
mkdir -p "$WS/tools"; G init "$WS/tools"; touch "$WS/tools/f"; G -C "$WS/tools" add -A; G -C "$WS/tools" commit -m init
mkdir -p "$TMP/elsewhere"; G -C "$WS/proja" worktree add "$TMP/elsewhere/wt-a" -b wt-a
mkdir -p "$WS/proja/.claude/worktrees/task-016"
printf '# test allow file\n%s\n' "$WS/hostowned" >"$TMP/allow"

run() { # run <expected-exit> <desc> <json> [container-flag]
  local expect="$1" desc="$2" json="$3" container="${4:-0}"
  echo "$json" | HOST_TAKEOVER_GUARD_CONTAINER="$container" HOST_TAKEOVER_GUARD_ROOTS="$WS" \
    HOST_TAKEOVER_GUARD_ALLOW_FILE="$TMP/allow" python3 "$HOOK" >/dev/null 2>&1
  local got=$?
  if [ "$got" = "$expect" ]; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($desc): expected exit $expect got $got"; fi
}
tb() { # tb <exp> <desc> <cwd> <command> [container-flag]
  run "$1" "$2" "$(jq -n --arg c "$3" --arg k "$4" '{tool_name:"Bash", cwd:$c, tool_input:{command:$k}}')" "${5:-0}"
}
ta() { # ta <exp> <desc> <cwd> <subagent_type> <prompt> [isolation]
  run "$1" "$2" "$(jq -n --arg c "$3" --arg s "$4" --arg p "$5" --arg i "${6:-}" \
    '{tool_name:"Agent", cwd:$c, tool_input:({subagent_type:$s, prompt:$p, description:"x"} + (if $i == "" then {} else {isolation:$i} end))}')"
}
ts() { # ts <exp> <desc> <cwd> <skill> <args>
  run "$1" "$2" "$(jq -n --arg c "$3" --arg s "$4" --arg a "$5" '{tool_name:"Skill", cwd:$c, tool_input:{skill:$s, args:$a}}')"
}

# --- Bash: project repo writes are blocked ------------------------------------------------
tb 2 "add in project cwd"            "$WS/proja" "git add -A"
tb 2 "commit in project cwd"         "$WS/proja" "git commit -m 'feat: x'"
tb 2 "commit from project subdir"    "$WS/proja/.claude/worktrees/task-016" "git commit -m x"
tb 2 "cd then commit"                "$WS" "cd $WS/proja && git commit -m x"
tb 2 "relative cd then add"          "$WS" "cd proja && git add ."
tb 2 "git -C project commit"         "$WS" "git -C $WS/proja commit -m x"
tb 2 "git -C level-2 project add"    "$WS" "git -C $WS/client/projb add ."
tb 2 "--work-tree project"           "$WS" "git --work-tree=$WS/proja add ."
tb 2 "out-of-tree worktree commit"   "$TMP/elsewhere/wt-a" "git commit -m x"
tb 2 "-C out-of-tree worktree"       "$WS" "git -C $TMP/elsewhere/wt-a add -A"
tb 2 "env prefix commit"             "$WS/proja" "GIT_AUTHOR_NAME=x git commit -m x"
tb 2 "heredoc commit message"        "$WS/proja" $'git commit -F - <<\'EOF\'\nfeat: x\n\nbody\nEOF'
tb 2 "commit after status"           "$WS/proja" "git status && git add -A && git commit -m x"
tb 2 "merge"                         "$WS/proja" "git merge feature/x"
tb 2 "cherry-pick"                   "$WS/proja" "git cherry-pick abc123"
tb 2 "rebase"                        "$WS/proja" "git rebase main"
tb 2 "revert"                        "$WS/proja" "git revert HEAD"
tb 2 "bare stash"                    "$WS/proja" "git stash"
tb 2 "stash pop"                     "$WS/proja" "git stash pop"
tb 2 "worktree add"                  "$WS/proja" "git worktree add ../wt-new -b wt-new"
tb 2 "bash -c wrapper"               "$WS" "bash -c \"cd $WS/proja && git commit -m x\""
tb 2 "eval wrapper"                  "$WS/proja" "eval git commit -m x"
tb 2 "ddev exec commit"              "$WS/proja" "ddev exec git commit -m x"
tb 2 "ddev exec bash -c commit"      "$WS/client/projb" "ddev exec bash -c 'git add -A && git commit -m x'"
tb 2 "docker exec ddev web commit"   "$WS" "docker exec -it ddev-projb-shop-web git commit -m x"
tb 2 "unbalanced quote fallback"     "$WS/proja" "git commit -m \"x"

# --- Bash: allowed ---------------------------------------------------------------------------
tb 0 "status in project"             "$WS/proja" "git status && git log --oneline -3 && git diff"
tb 0 "stash list/show"               "$WS/proja" "git stash list; git stash show"
tb 0 "worktree list"                 "$WS/proja" "git worktree list"
tb 0 "fetch + branch list"           "$WS/proja" "git fetch && git branch -a"
tb 0 "host-owned repo commit"        "$WS/hostowned" "git add -A && git commit -m x"
tb 0 "-C host-owned commit"          "$WS" "git -C $WS/hostowned commit -m x"
tb 0 "plain repo commit"             "$WS/tools" "git commit -m x"
tb 0 "-C plain repo from project"    "$WS/proja" "git -C $WS/tools commit -m x"
tb 0 "cd away from project"          "$WS/proja" "cd $WS/tools && git commit -m x"
tb 0 "echo mentions git commit"      "$WS/proja" "echo 'git commit -m x'"
tb 0 "grep for git add"              "$WS/proja" "grep -rn 'git add' ."
tb 0 "no git at all"                 "$WS/proja" "ls -la && cat README"
tb 0 "commit outside any repo"       "$WS" "git commit -m x"
tb 0 "container: anything goes"      "$WS/proja" "git commit -m x" 1
tb 0 "ddev exec read-only"           "$WS/proja" "ddev exec git status"

# --- Agent ----------------------------------------------------------------------------------
ta 2 "tdd-worker, prompt names worktree" "$WS" "hcf:tdd-worker" "Implement task 016 in $WS/proja/.claude/worktrees/task-016"
ta 2 "tdd-worker, cwd project"       "$WS/proja" "hcf:tdd-worker" "Implement task 3"
ta 2 "unprefixed tdd-worker"         "$WS" "tdd-worker" "work in $WS/client/projb"
ta 2 "standards-enforcer"            "$WS" "hcf:standards-enforcer" "fix files in $WS/client/projb/app"
ta 2 "devils-advocate on plan"       "$WS" "hcf:devils-advocate" "review $WS/proja/.claude/plans/016/plan.md"
ta 2 "worktree isolation in project" "$WS/proja" "general-purpose" "do a thing" "worktree"
ta 0 "tdd-worker on plain repo"      "$WS/tools" "hcf:tdd-worker" "Implement task 1 in $WS/tools"
ta 0 "tdd-worker on host-owned"      "$WS" "hcf:tdd-worker" "Implement in $WS/hostowned"
ta 0 "Explore a project (assist)"    "$WS" "Explore" "find X in $WS/proja"
ta 0 "general-purpose assist"        "$WS" "general-purpose" "summarise $WS/proja/README"
ta 0 "worktree isolation elsewhere"  "$WS/tools" "general-purpose" "x" "worktree"
ta 0 "pb-hcf non-worker agent"       "$WS/proja" "pb-hcf:codegraph-reviewer" "review"

# --- Skill ----------------------------------------------------------------------------------
ts 2 "plan-orchestrate in project"   "$WS/proja" "hcf:plan-orchestrate" ""
ts 2 "plan-orchestrate by plan path" "$WS" "hcf:plan-orchestrate" "$WS/proja/.claude/plans/016-stitch-types"
ts 2 "plan-create for project"       "$WS" "hcf:plan-create" "stitch types for $WS/client/projb"
ts 0 "plan-orchestrate plain repo"   "$WS/tools" "hcf:plan-orchestrate" ""
ts 0 "plan-orchestrate host-owned"   "$WS/hostowned" "hcf:plan-orchestrate" ""
ts 0 "pb-hcf wire is tooling"        "$WS/proja" "pb-hcf:wire" ""
ts 0 "unrelated skill"               "$WS/proja" "code-review" ""

# --- robustness -------------------------------------------------------------------------------
run 0 "malformed json"               "not json"
run 0 "other tool"                   "$(jq -n --arg c "$WS/proja" '{tool_name:"Edit", cwd:$c, tool_input:{file_path:"x"}}')"
run 0 "missing tool_input"           '{"tool_name":"Bash"}'

echo "host-takeover-guard: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
