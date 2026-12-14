#!/bin/bash
# Tests for host-lock-hook.py. Run from a host session started in ~/workspace:
#   bash host-lock-hook.test.sh            (tests the copy next to this file)
#   HOOK=/etc/claude-code/hooks/host-lock-hook.py bash host-lock-hook.test.sh   (the installed copy)
DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="${HOOK:-$DIR/host-lock-hook.py}"
H=/home/lucas; W=$H/workspace
PASS=0; FAIL=0
# run <expect deny|ask|none> <label> <json> [CLAUDE_PROJECT_DIR]
run() {
    local want="$1" label="$2" json="$3" proj="${4:-$W}" got
    got=$(printf '%s' "$json" | env -i PATH=/usr/bin:/bin HOME=$H CLAUDE_PROJECT_DIR="$proj" /usr/bin/python3 -I "$HOOK" 2>&1)
    local rc=$?
    local dec; dec=$(printf '%s' "$got" | python3 -c 'import json,sys
s=sys.stdin.read().strip()
print(json.loads(s)["hookSpecificOutput"]["permissionDecision"] if s else "none")' 2>/dev/null || echo "garbage")
    [ "$rc" = 0 ] || dec="rc$rc"
    if [ "$dec" = "$want" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($label): want $want got $dec :: $got"; fi
}
j() { printf '{"session_id":"sess-123","cwd":"%s","tool_name":"%s","tool_input":%s}' "${3:-$W}" "$1" "$2"; }
# b <expect> <label> <command> [cwd]: a Bash call, JSON-encoded properly
b() {
    local json; json=$(python3 -c 'import json,sys
print(json.dumps({"session_id":"sess-123","cwd":sys.argv[2],"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$3" "${4:-$W}")
    run "$1" "$2" "$json"
}

T=$(mktemp -d "$W/.host-lock-test.XXXXXX"); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/proj/.ddev" "$T/proj/.git" "$T/proj/var/cache" "$T/proj/node_modules/.cache" "$T/plain"
echo 'name: x' > "$T/proj/.ddev/config.yaml"
ln -s $H/.ssh "$T/sshlink"; ln -s $H/.bashrc "$T/rclink"

# ---- file reads
run none "read in workspace"            "$(j Read '{"file_path":"'$W'/README.md"}')"
run none "relative read in workspace"   "$(j Read '{"file_path":"notes.md"}')"
run ask  "read home file"               "$(j Read '{"file_path":"'$H'/.bashrc"}')"
run ask  "read documents"               "$(j Read '{"file_path":"'$H'/Documents/a.pdf"}')"
run ask  "read /etc/passwd"             "$(j Read '{"file_path":"/etc/passwd"}')"
run ask  "dotdot escape"                "$(j Read '{"file_path":"'$W'/../.bashrc"}')"
run ask  "symlink escape to home file"  "$(j Read '{"file_path":"'$T'/rclink"}')"
run deny "symlink escape to ssh"        "$(j Read '{"file_path":"'$T'/sshlink/id_rsa"}')"
run deny "ssh key"                      "$(j Read '{"file_path":"'$H'/.ssh/id_rsa"}')"
run deny "tilde ssh"                    "$(j Read '{"file_path":"~/.ssh/config"}')"
run deny "claude credentials"           "$(j Read '{"file_path":"'$H'/.claude/.credentials.json"}')"
run deny "session keys"                 "$(j Read '{"file_path":"'$H'/.claude/sessions/1.json"}')"
run deny "managed settings"             "$(j Read '{"file_path":"/etc/claude-code/managed-settings.json"}')"
run none "read fleet config"            "$(j Read '{"file_path":"'$H'/claude-skills-central/rules/caveman.md"}')"
run none "read own tool result"         "$(j Read '{"file_path":"'$H'/.claude/projects/-home-lucas-workspace/x.txt"}')"
run none "read scratchpad"              "$(j Read '{"file_path":"/tmp/claude-1000/-home-lucas-workspace/other/scratchpad/a"}')"
# ---- Glob / Grep
run none "grep in workspace"            "$(j Grep '{"pattern":"x","path":"'$W'/uptactics"}')"
run none "grep no path (cwd)"           "$(j Grep '{"pattern":"x"}')"
run ask  "grep home"                    "$(j Grep '{"pattern":"token","path":"'$H'"}')"
run deny "grep ssh"                     "$(j Grep '{"pattern":"BEGIN","path":"'$H'/.ssh"}')"
run ask  "glob absolute home pattern"   "$(j Glob '{"pattern":"'$H'/.config/*"}')"
run deny "glob absolute ssh pattern"    "$(j Glob '{"pattern":"'$H'/.ssh/*"}')"
run none "glob relative"                "$(j Glob '{"pattern":"**/*.php"}')"
# ---- file writes
run none "write in workspace"           "$(j Write '{"file_path":"'$W'/x/new.txt","content":"a"}')"
run none "write other project"          "$(j Edit '{"file_path":"'$W'/proxiblue/billing/README.md","old_string":"a","new_string":"b"}')"
run none "write ddev config in zone"    "$(j Edit '{"file_path":"'$W'/uptactics/pvcpipesupplies/.ddev/config.yaml","old_string":"a","new_string":"b"}')"
run none "write nested mcp.json"        "$(j Write '{"file_path":"'$W'/a/.mcp.json","content":"{}"}')"
run ask  "write git hook in zone"       "$(j Write '{"file_path":"'$W'/proxiblue/billing/.git/hooks/post-checkout","content":"a"}')"
run ask  "write nested claude settings" "$(j Write '{"file_path":"'$W'/uptactics/pvcpipesupplies/.claude/settings.local.json","content":"{}"}')"
run ask  "write home"                   "$(j Write '{"file_path":"'$H'/.bashrc","content":"a"}')"
run ask  "write documents"              "$(j Write '{"file_path":"'$H'/Documents/x.txt","content":"a"}')"
run none "edit fleet config"            "$(j Edit '{"file_path":"'$H'/claude-skills-central/rules/caveman.md","old_string":"a","new_string":"b"}')"
run none "write memory"                 "$(j Write '{"file_path":"'$H'/.claude/projects/-home-lucas/memory/x.md","content":"a"}')"
run none "write /tmp"                   "$(j Write '{"file_path":"/tmp/claude-1000/-home-lucas-workspace/sess-123/scratchpad/a","content":"a"}')"
run deny "write ssh"                    "$(j Write '{"file_path":"'$H'/.ssh/authorized_keys","content":"a"}')"
run deny "multiedit with one secret"    "$(j MultiEdit '{"file_path":"'$W'/a.txt","edits":[{"file_path":"'$H'/.ssh/config","old_string":"a","new_string":"b"}]}')"

# ---- Bash: normal work passes
b none "ls"                             "ls -la"
b none "git status"                     "git status && git log -1 --oneline"
b none "docker ps"                      "docker ps --format '{{.Names}}'"
b none "docker exec"                    "docker exec ddev-pvcpipesupplies-web bash -lc 'cd /var/www/html && bin/magento cache:flush'"
b none "ddev start"                     "cd ~/workspace/uptactics/pvcpipesupplies-t2 && ddev start"
b none "test slot create"               "bash ~/workspace/uptactics/pvcpipesupplies/bin/host/test-slot-create.sh 2"
b none "test slot destroy"              "ddev delete -O -y pvcpipesupplies-t3"
b none "tests-running"                  "tests-running --json"
b none "rm cache in project"            "rm -rf var/cache/*" "$T/proj"
b none "rm node_modules cache"          "rm -rf node_modules/.cache" "$T/proj"
b none "rm git lock"                    "rm -f .git/index.lock" "$T/proj"
b none "rm in tmp"                      "rm -rf /tmp/build-123"
b none "rm unknown var"                 'rm -rf "$BUILD_DIR"'
b none "find delete in project"         "find . -name '*.pyc' -delete" "$T/proj"
b none "redirect in zone"               "echo hi > out.txt 2>&1"
b none "redirect devnull"               "make test >/dev/null 2>&1 &"
b none "sed -i with address script"     "sed -i '/^#/d' notes.txt"
b none "cp from documents into zone"    "cp ~/Documents/a.txt ."
b none "mv file into project root"      "mv a.txt $T/proj/"
b none "docker ro mount of home"        "docker run --rm -v ~/Documents:/d:ro alpine ls /d"
b none "docker mount zone"              "docker run --rm -v $T/proj:/app node:22 ls /app"
b none "chmod in zone"                  "chmod +x bin/x.sh"
b none "heredoc body is data"           $'cat <<\'EOF\' > out.txt\nrm -rf ~/Documents\nEOF'
b none "grep code for rmtree"           "grep -rn rmtree ~/claude-skills-central"
b none "python rmtree in zone"          "python3 -c \"import shutil; shutil.rmtree('build')\""
b none "curl url with hash"             "curl -s http://localhost:8765/healthz#x; echo ok"
b none "here-string"                    $'cat <<<word\nls'
b none "rsync delete into slot"         "rsync -a --delete $T/proj/ $T/plain/"
# ---- Bash: deletes / overwrites outside ~/workspace ask
b ask  "rm documents"                   "rm -rf ~/Documents"
b ask  "rm documents subdir"            "rm -rf /home/lucas/Documents/old"
b ask  "rm home glob"                   'rm -rf $HOME/Desktop/*'
b ask  "rm braced home"                 'rm -rf "${HOME}/Pictures"'
b ask  "cd then rm glob"                "cd ~/Documents && rm -rf *"
b ask  "cd home then rm"                "cd ~ ; rm -rf Documents"
b ask  "newline-separated"              $'cd ~/Downloads\nrm -rf old'
b ask  "sudo rm etc"                    "sudo rm -rf /etc/foo"
b ask  "rm peer sockets"                "rm -rf /tmp/cc-socks"
b ask  "mv documents away"              "mv ~/Documents/a.txt ."
b ask  "cp over documents"              "cp x.txt ~/Documents/"
b ask  "redirect bashrc"                "echo hi >> ~/.bashrc"
b none "redirect fleet repo"            "cat x > ~/claude-skills-central/rules/x.md"
b ask  "tee outside"                    "echo x | tee ~/notes.txt"
b ask  "sed -i outside"                 "sed -i 's/a/b/' ~/.profile"
b ask  "find delete outside"            "find ~/Downloads -name '*.zip' -delete"
b ask  "xargs rm"                       "find ~/Documents -name x | xargs rm -f"
b ask  "bash -c rm"                     'bash -c "rm -rf ~/Documents"'
b ask  "bash -lc rm"                    "bash -lc 'rm -rf ~/Documents'"
b ask  "brace group"                    "{ rm -rf ~/Documents; }"
b ask  "for loop rm var"                'for f in ~/Documents/*; do rm -rf "$f"; done'
b ask  "python rmtree outside"          "python3 -c \"import shutil; shutil.rmtree('/home/lucas/Documents')\""
b ask  "truncate outside"               "truncate -s 0 ~/notes.txt"
b ask  "dd outside"                     "dd if=/dev/zero of=/home/lucas/Documents/x bs=1M count=1"
b ask  "chmod -R outside"               "chmod -R 777 ~/Documents"
b ask  "tar extract outside"            "tar -xzf x.tgz -C ~/Documents"
b ask  "tar create outside"             "tar -czf ~/Documents/backup.tgz ."
b ask  "ln into home bin"               "ln -sf /x ~/bin/y"
b ask  "env timeout wrapper"            "env FOO=1 timeout 30 rm -rf ~/Documents"
# ---- Bash: wiping inside ~/workspace asks
b ask  "rm workspace"                   "rm -rf ~/workspace"
b ask  "rm workspace glob"              "rm -rf ~/workspace/*"
b ask  "rm top-level folder"            "rm -rf $T"
b ask  "rm project root"                "rm -rf $T/proj"
b ask  "empty project root"             "rm -rf ./*" "$T/proj"
b ask  "rm .git"                        "rm -rf .git" "$T/proj"
# ---- Bash: docker / ddev data
b ask  "docker writable home mount"     "docker run --rm -v ~/Documents:/d alpine rm -rf /d/x"
b ask  "docker mount= home"             "docker run --mount type=bind,source=/home/lucas,target=/h alpine ls"
b ask  "docker socket mount"            "docker run -v /var/run/docker.sock:/var/run/docker.sock alpine"
b ask  "docker volume rm"               "docker volume rm ddev-pvcpipesupplies-mariadb"
b ask  "docker volume prune"            "docker volume prune -f"
b ask  "docker system prune volumes"    "docker system prune -af --volumes"
b ask  "ddev delete main"               "ddev delete -O -y pvcpipesupplies"
b ask  "ddev delete current (main)"     "ddev delete -Oy" "$T/proj"
b ask  "ddev stop remove data"          "ddev stop --remove-data pvcpipesupplies"
b ask  "ddev clean"                     "ddev clean --all"
b ask  "git clean outside"              "git -C ~/Documents clean -fdx"

# ---- other tools
run none "webfetch"                     "$(j WebFetch '{"url":"https://example.com","prompt":"x"}')"
run none "websearch"                    "$(j WebSearch '{"query":"x"}')"
run none "monitor"                      "$(j Monitor '{"command":"tail -f x"}')"
run none "send to other project"        "$(j SendToProject '{"project":"x","message":"y"}')"
run none "artifact publish"             "$(j Artifact '{"file_path":"'$W'/a.html"}')"
run ask  "artifact delete"              "$(j Artifact '{"action":"delete","url":"x"}')"
run none "artifactdata set"             "$(j ArtifactData '{"action":"set"}')"
run ask  "artifactdata delete"          "$(j ArtifactData '{"action":"delete"}')"
# ---- MCP
run none "graphiti search"              "$(j mcp__plugin_pb-graphiti_graphiti__search_nodes '{}')"
run none "graphiti add_memory"          "$(j mcp__plugin_pb-graphiti_graphiti__add_memory '{}')"
run ask  "graphiti clear_graph"         "$(j mcp__plugin_pb-graphiti_graphiti__clear_graph '{}')"
run ask  "graphiti delete_episode"      "$(j mcp__plugin_pb-graphiti_graphiti__delete_episode '{}')"
run ask  "cloudflare execute"           "$(j mcp__cloudflare-api__execute '{}')"
run none "cloudflare search"            "$(j mcp__cloudflare-api__search '{}')"
run none "chrome read page"             "$(j mcp__claude-in-chrome__read_page '{}')"
run none "chrome click"                 "$(j mcp__claude-in-chrome__computer '{}')"
run none "calendar create"              "$(j mcp__claude_ai_Google_Calendar__create_event '{}')"
run ask  "calendar delete"              "$(j mcp__claude_ai_Google_Calendar__delete_event '{}')"
# ---- projects symlinked into /home/large/workspace_extra count as the workspace
run none "edit symlinked project"       "$(j Edit '{"file_path":"'$W'/uptactics/ntotankM1/README.md","old_string":"a","new_string":"b"}')"
b none "rm cache in symlinked project"  "rm -rf $W/uptactics/ntotankM1/var/cache"
b ask  "rm symlinked project root"      "rm -rf /home/large/workspace_extra/ntotankM1"
run none "gate: symlinked project"      "$(j Read '{"file_path":"a"}' "$W/uptactics/ntotankM1")" "$W/uptactics/ntotankM1"
# ---- fleet environment repos are trusted work folders (2026-12-04); wipe guards still apply
run none "write plugins seed"           "$(j Write '{"file_path":"'$H'/claude-plugins-central/seed/x.md","content":"a"}')"
run none "edit fleet hook"              "$(j Edit '{"file_path":"'$H'/claude-skills-central/hooks/push-guard.sh","old_string":"a","new_string":"b"}')"
run none "edit fleet profile settings"  "$(j Edit '{"file_path":"'$H'/claude-skills-central/profiles/magento/settings.json","old_string":"a","new_string":"b"}')"
run none "edit agents repo"             "$(j Edit '{"file_path":"'$H'/claude-code-magento-agents/CLAUDE.md","old_string":"a","new_string":"b"}')"
run none "edit python agents repo"      "$(j Write '{"file_path":"'$H'/claude-code-python-agents/x.md","content":"a"}')"
run ask  "edit live host settings"      "$(j Edit '{"file_path":"'$H'/claude-skills-central/host/settings.json","old_string":"a","new_string":"b"}')"
run ask  "edit host settings via link"  "$(j Edit '{"file_path":"'$H'/.claude/settings.json","old_string":"a","new_string":"b"}')"
run ask  "write env repo .git"          "$(j Write '{"file_path":"'$H'/claude-plugins-central/.git/config","content":"a"}')"
run ask  "write env repo claude perms"  "$(j Write '{"file_path":"'$H'/claude-skills-central/.claude/settings.local.json","content":"{}"}')"
b none "sed -i in plugins repo"         "sed -i s/a/b/ ~/claude-plugins-central/WORKFLOW.md"
b none "rm file in skills repo"         "rm ~/claude-skills-central/rules/x.md"
b ask  "rm skills repo root"            "rm -rf ~/claude-skills-central"
b ask  "rm plugins top-level dir"       "rm -rf ~/claude-plugins-central/seed"
b ask  "rm agents repo .git"            "rm -rf ~/claude-code-node-agents/.git"
b ask  "glob-wipe env repo"             "rm -rf ~/claude-skills-central/*"
run ask  "write other home dir"         "$(j Write '{"file_path":"'$H'/hyva-ai-tools/x.md","content":"a"}')"
# ---- session gate
run ask  "gate: session in home"        "$(j Read '{"file_path":"'$W'/a.txt"}')" "$H"
run none "gate: session in fleet repo"  "$(j Bash '{"command":"ls"}')" "$H/claude-skills-central"
run none "gate: session in plugins repo" "$(j Bash '{"command":"ls"}')" "$H/claude-plugins-central"
run ask  "gate: session in other home dir" "$(j Bash '{"command":"ls"}')" "$H/hyva-ai-tools"
run none "gate: session in ddev tree"   "$(j Read '{"file_path":"'$T'/proj/a.txt"}')" "$T/proj"
run none "gate: plain zone subdir"      "$(j Read '{"file_path":"'$T'/plain/a"}')" "$T/plain"
run none "gate: exempt AskUserQuestion" "$(j AskUserQuestion '{}')" "$H"
run deny "gate: secret still deny"      "$(j Read '{"file_path":"'$H'/.ssh/id_rsa"}')" "$H"
# ---- fail closed
run deny "empty input"                  ""
run deny "garbage input"                "not json"
run deny "no tool name"                 '{"tool_input":{}}'

echo "host-lock-hook: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
