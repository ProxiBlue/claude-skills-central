#!/bin/bash
# Test suite for host-takeover-guard.py — fake workspace with container projects, a host-owned
# repo, a plain repo and an out-of-tree worktree; feed PreToolUse JSON, assert exit code.
# Run: bash host-takeover-guard.test.sh

HOOK="$(cd "$(dirname "$0")" && pwd)/host-takeover-guard.py"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
WS="$TMP/ws"
CR="$TMP/container-root/html"   # stands for /var/www/html; never created, as on the host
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
    HOST_TAKEOVER_GUARD_ALLOW_FILE="$TMP/allow" HOST_TAKEOVER_GUARD_CONTAINER_ROOT="$CR" \
    python3 "$HOOK" >/dev/null 2>&1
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

# --- Bash: host-tickets #32, the target sits in a shell variable ------------------------------
# \$p reaches the hook unexpanded, as it does in a real Bash tool call.
LOOP='for p in client/projb proja; do
  files=$(git -C $p ls-files -m)
  git -C $p add -A -- $files
  git -C $p commit -q -F $M -- $files
done'
tb 2 "#32 reported loop, as it ran"   "$WS" "$LOOP"
tb 2 "#32 loop: add alone"            "$WS" 'for p in client/projb proja; do git -C $p add -A; done'
tb 2 "#32 loop: commit alone"         "$WS" 'for p in client/projb proja; do git -C $p commit -q -m x; done'
tb 2 "#32 git -C \"\$REPO\" add"       "$WS" 'git -C "$REPO" add .'
tb 2 "#32 cd \"\$d\" && git add"       "$WS" 'cd "$d" && git add -A'
tb 2 "loop: one project among plain repos" "$WS" 'for p in tools hostowned proja; do git -C $p commit -m x; done'
tb 2 "loop: first command after do, literal path" "$WS" "for i in 1 2; do git -C $WS/proja add .; done"
tb 2 "if body in project cwd"         "$WS/proja" "if true; then git commit -m x; fi"
tb 2 "while-read loop"                "$WS" 'ls | while read d; do git -C "$d" add -A; done'
tb 2 "glob loop"                      "$WS" 'for d in */; do git -C "$d" add -A; done'
tb 2 "loop over command output"       "$WS" 'for d in $(ls); do git -C $d commit -m x; done'
tb 2 "unresolved -C from a plain repo" "$WS/tools" 'git -C $p commit -m x'
tb 2 "variable set to a project"      "$WS" "p=$WS/proja; git -C \$p commit -m x"
tb 2 "variable set, relative cd"      "$WS" 'd=proja; cd $d && git add .'
tb 2 "variable re-read from input"    "$WS" "p=$WS/tools; read p; git -C \$p commit -m x"
tb 2 "cd \$d ; git commit"            "$WS" 'cd "$d"; git commit -m x'
tb 2 "pushd \$d"                      "$WS" 'pushd "$d" && git add .'
tb 2 "cd - back to somewhere"         "$WS/tools" "cd - && git commit -m x"
tb 2 "GIT_DIR project"                "$WS" "GIT_DIR=$WS/proja/.git git add ."
tb 2 "GIT_DIR unresolved"             "$WS" 'GIT_DIR=$g git commit -m x'
tb 2 "GIT_WORK_TREE + GIT_DIR project" "$WS/tools" "GIT_WORK_TREE=$WS/proja GIT_DIR=$WS/proja/.git git add -A"
tb 2 "exported GIT_DIR project"       "$WS/tools" "export GIT_DIR=$WS/proja/.git; git commit -m x"
tb 2 "--git-dir project"              "$WS" "git --git-dir $WS/proja/.git commit -m x"
tb 2 "--git-dir= unresolved"          "$WS" 'git --git-dir=$x add .'
tb 2 "--work-tree unresolved"         "$WS" 'git --work-tree "$w" add .'
tb 2 "-C \$(pwd)/project"             "$WS" 'git -C $(pwd)/proja add .'
tb 2 "-C command substitution"        "$WS" 'git -C $(cat /tmp/x) add .'
tb 2 "-C backticks"                   "$WS" 'git -C `cat /tmp/x` commit -m x'
tb 2 "toplevel of a project cwd"      "$WS/proja/.ddev" 'git -C "$(git rev-parse --show-toplevel)" add -A'
tb 2 "write inside \$( )"             "$WS" "out=\$(git -C $WS/proja commit -m x 2>&1)"
tb 2 "line continuation"              "$WS" "git -C $WS/proja \\
  commit -m x"
tb 2 "read then write in one subshell" "$WS/proja" "(git status); git commit -m x"
tb 2 "subshell cd does not leak out"  "$WS" "cd $WS/proja; (cd $WS/tools && git status); git add -A"
tb 2 "xargs placeholder"              "$WS" "ls | xargs -I{} git -C {} add -A"
tb 2 "xargs in project cwd"           "$WS/proja" "git ls-files -m | xargs git add"
tb 2 "find -execdir"                  "$WS" "find . -name .git -execdir git add -A \\;"
tb 2 "timeout wrapper"                "$WS/proja" "timeout 30 git commit -m x"
tb 2 "bash -c with unresolved cd"     "$WS" "bash -c 'cd \"\$d\" && git add -A'"
tb 2 "ddev exec from unresolved cwd"  "$WS" 'cd "$d" && ddev exec git commit -m x'
tb 2 "subcommand in a variable"       "$WS/proja" 'git $verb -m x'
tb 2 "unbalanced quote, unresolved -C" "$WS" 'git -C $p commit -m "x'
tb 2 "git rm"                         "$WS/proja" "git rm -q f"
tb 2 "git mv"                         "$WS/proja" "git mv a b"
tb 2 "git reset --hard"               "$WS/proja" "git reset --hard HEAD~1"
tb 2 "git push"                       "$WS/proja" "git push origin main"
tb 2 "git checkout branch"            "$WS/proja" "git checkout main"
tb 2 "git checkout -- file"           "$WS/proja" "git checkout -- README"
tb 2 "git switch"                     "$WS/proja" "git switch -c feature/x"
tb 2 "git restore"                    "$WS/proja" "git restore ."
tb 2 "git tag create"                 "$WS/proja" "git tag v1.0"
tb 2 "git tag annotated"              "$WS/proja" "git tag -a v1.0 -m release"
tb 2 "git tag delete"                 "$WS/proja" "git tag -d v1.0"
tb 2 "git -C \$p push"                "$WS" 'git -C $p push'

# --- Bash: still allowed, the target is proven or nothing is written ----------------------------
tb 0 "loop over plain + host-owned repos" "$WS" 'for p in tools hostowned; do git -C $p add -A; git -C $p commit -m x; done'
tb 0 "variable set to a plain repo"   "$WS" "p=$WS/tools; git -C \$p commit -m x"
tb 0 "\${p} form, plain repo"         "$WS" "p=$WS/tools; git -C \"\${p}\" add -A"
tb 0 "read with unresolved -C"        "$WS" 'git -C "$REPO" status && git -C $p log --oneline -3'
tb 0 "read after unresolved cd"       "$WS" 'cd "$d" && git status && git diff'
tb 0 "read loop over projects"        "$WS" 'for p in proja client/projb; do git -C $p status --short; done'
tb 0 "variable is a pathspec, not a target" "$WS/tools" 'git add "$f" && git commit -F "$M"'
tb 0 "heredoc message via \$(cat)"    "$WS/tools" $'git commit -m "$(cat <<\'EOF\'\nfix: don\'t (1) break\n\ngit add in '"$WS/proja"$' is blocked\nEOF\n)"'
tb 2 "heredoc message via \$(cat), project" "$WS/proja" $'git commit -m "$(cat <<\'EOF\'\nfix: don\'t (1) break\nEOF\n)"'
tb 0 "\$PWD in a plain repo"          "$WS/tools" 'cd "$PWD" && git commit -m x'
tb 0 "toplevel of a plain repo"       "$WS/tools" 'git -C "$(git rev-parse --show-toplevel)" add -A'
tb 0 "subshell in a plain repo"       "$WS/proja" "(cd $WS/tools && git commit -m x); git status"
tb 0 "pushd plain, popd, read"        "$WS/proja" "pushd $WS/tools && git commit -m x; popd; git status"
tb 0 "quoted text with \$p"           "$WS" "echo 'git -C \$p commit -m x'"
tb 0 "unresolved cd, no git write"    "$WS" 'cd "$d" && ls && git fetch'
tb 0 "stash list with unresolved -C"  "$WS" 'git -C $p stash list'
tb 0 "tag listing"                    "$WS/proja" "git tag && git tag -l 'v*' && git tag --list --sort=-creatordate && git tag -n1"
tb 0 "tag --contains"                 "$WS/proja" "git tag --contains HEAD"
tb 0 "push --dry-run"                 "$WS/proja" "git push --dry-run origin main"
tb 0 "new verbs in a plain repo"      "$WS/tools" "git checkout -b x && git reset --hard && git push && git tag v1 && git rm -q f"
tb 0 "new verbs in host-owned repo"   "$WS/hostowned" "git switch main && git restore . && git mv a b"
tb 0 "xargs in a plain repo"          "$WS/tools" "git ls-files -m | xargs git add"
tb 0 "comment line with apostrophe"   "$WS/tools" $'# don\'t stage the project\ngit commit -m x'
tb 0 "container: unresolved is fine"  "$WS" 'git -C $p commit -m x' 1

# --- Bash: a script written with a heredoc, then run (found by replaying real host calls) -------
# $CR stands for /var/www/html: the path a project has inside its container, absent on the host.
tb 2 "script file: commit in container path" "$WS/proja" "cat > var/x.sh <<'EOF'
cd $CR/.claude/worktrees/t || exit 2
git add a.py b.py
git commit -q -m \"don't break\"
EOF
ddev exec bash var/x.sh"
tb 2 "script file: merge, from outside the project" "$WS" "cat > /tmp/ff.sh <<'EOF'
cd $CR/.claude/worktrees/t || exit 2
git merge --ff-only abc123 && git log --oneline -1
EOF
echo written"
tb 2 "script file: checkout -- file"  "$WS/proja" "cat > var/revert.sh <<'EOF'
cd $CR || exit 2
git checkout -- src/a.py
EOF"
tb 2 "script file, no cd, project cwd" "$WS/proja" "cat > var/x.sh <<'EOF'
git add -A
EOF"
tb 2 "bash heredoc"                   "$WS" "bash <<'EOF'
cd proja
git add -A
EOF"
tb 2 "ddev exec bash heredoc"         "$WS/proja" "ddev exec bash <<'EOF'
git commit -m x
EOF"
tb 2 "git -C container path"          "$WS" "git -C $CR commit -m x"
tb 2 "unresolved leaf under a project" "$WS" "for pair in a:1 b:2; do git -C $WS/proja/.claude/worktrees/\${pair%%:*} add -A; done"
tb 0 "script file in a host-owned DDEV repo" "$WS/hostowned" "cat > var/x.sh <<'EOF'
cd $CR || exit 2
git add -A && git commit -q -m post
EOF
ddev exec bash var/x.sh"
tb 2 "script file: cd project, then container path" "$WS" "cd proja && cat > var/x.sh <<'EOF'
cd $CR/sub || exit 2
git commit -q -m x
EOF"
tb 2 "bad quote: later line still judged" "$WS" "R=$WS/proja
cd \$R
echo don't
git commit -m x"
tb 0 "bad quote: later line in a plain repo" "$WS" "R=$WS/tools
cd \$R
echo don't
git commit -m x"
tb 0 "script file: read-only"         "$WS/proja" "cat > var/read.sh <<'EOF'
# Read-only: the branch's hunks.
cd $CR/.claude/worktrees/t || exit 1
base=\$(git merge-base HEAD main)
git diff \"\$base\" main -- src/a.py
EOF
ddev exec bash var/read.sh"
tb 0 "heredoc to a .md file is text"  "$WS/tools" "cat > /tmp/body.md <<'EOF'
Bug: \`git -C \$p commit\` gets through, the guard can't map it.
- \`cd \"\$d\" && git add -A\`
git -C $CR commit -m x
EOF
gh issue create -R o/r --title t --body-file /tmp/body.md"
tb 0 "python heredoc is not shell"    "$WS/tools" "python3 - <<'EOF'
s = '''git -C \"\$STAGE\" add -A'''
print(\"don't\")
EOF"
tb 0 "heredoc over ssh is remote"     "$WS/tools" "ssh prod bash <<'EOF'
cd $CR && git pull
EOF"

# --- Bash: branch, plumbing and the other verbs that change a repo ------------------------------
tb 2 "branch delete"                  "$WS/proja" "git branch -D feature/x"
tb 2 "branch create"                  "$WS/proja" "git branch chore/x abc123"
tb 2 "commit-tree plumbing"           "$WS/proja" 'git commit-tree "$TREE" -p main -m x'
tb 2 "update-ref plumbing"            "$WS/proja" "git update-ref refs/heads/main abc123"
tb 2 "update-index plumbing"          "$WS/proja" "git update-index --add --cacheinfo 100644,abc,f"
tb 2 "pull"                           "$WS/proja" "git pull --ff-only"
tb 2 "apply"                          "$WS/proja" "git apply /tmp/x.patch"
tb 2 "clean"                          "$WS/proja" "git clean -fd"
tb 0 "branch listing"                 "$WS/proja" "git branch && git branch -a && git branch -vv && git branch --show-current && git branch --merged main"
tb 0 "clean dry run"                  "$WS/proja" "git clean -n"
tb 0 "merge-base, ls-remote, fetch"   "$WS/proja" "git merge-base HEAD main; git ls-remote --heads origin x; git fetch origin"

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
