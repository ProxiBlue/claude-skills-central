#!/bin/bash
# Tests for scripts/claude-pro (second-account launcher, Lucas 2026-12-07). Setup only; never launches.
# Run: bash claude-pro.test.sh

DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/claude-pro"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
M="$T/main"; P="$T/pro"; J="$T/main.json"
mkdir -p "$M/sessions" "$M/projects" "$M/rules" "$M/plugins"
echo '{}' > "$M/settings.local.json"
ln -s "$T/repo-settings.json" "$M/settings.json"; echo '{"x":1}' > "$T/repo-settings.json"
cat > "$J" <<'EOF'
{"oauthAccount":{"emailAddress":"main@example.test"},"userID":"u1","cachedGrowthBookFeatures":{"a":1},
 "mcpServers":{"context7":{"command":"c7"}},"projects":{"/w":{"hasTrustDialogAccepted":true}}}
EOF
export CLAUDE_PRO_SETUP_ONLY=1 CLAUDE_PRO_DIR="$P" CLAUDE_MAIN_DIR="$M" CLAUDE_MAIN_JSON="$J"
run() { "$S" 2>"$T/err"; echo $?; }

ok "first run exits 0"                "$(run)" "0"
ok "no warnings"                      "$(cat "$T/err")" ""
ok "pro dir is 0700"                  "$(stat -c %a "$P")" "700"
ok "sessions shared (peer registry)"  "$(readlink "$P/sessions")" "$M/sessions"
ok "projects shared (memory)"         "$(readlink "$P/projects")" "$M/projects"
ok "settings via main's link"         "$(readlink "$P/settings.json")" "$M/settings.json"
ok "settings resolve to repo file"    "$(cat "$P/settings.json")" '{"x":1}'
ok "plugins shared"                   "$(readlink "$P/plugins")" "$M/plugins"
ok "missing main item not linked"     "$([ -e "$P/skills" ] || [ -L "$P/skills" ] && echo y || echo n)" "n"
ok "credentials not shared"           "$([ -e "$P/.credentials.json" ] && echo y || echo n)" "n"
ok "seed has mcpServers"              "$(jq -c .mcpServers "$P/.claude.json")" '{"context7":{"command":"c7"}}'
ok "seed has projects"                "$(jq -c '.projects["/w"].hasTrustDialogAccepted' "$P/.claude.json")" "true"
ok "seed has no account"              "$(jq -c '.oauthAccount, .userID, .cachedGrowthBookFeatures' "$P/.claude.json" | tr '\n' ' ')" "null null null "
ok "pro .claude.json is 0600"         "$(stat -c %a "$P/.claude.json")" "600"

# Pro session writes its own state; a re-run keeps it and re-syncs only mcpServers.
jq '.oauthAccount = {"emailAddress":"pro@example.test"} | .numStartups = 3' "$P/.claude.json" > "$T/x" && mv "$T/x" "$P/.claude.json"
jq '.mcpServers.graphiti = {"url":"http://g"}' "$J" > "$T/x" && mv "$T/x" "$J"
ok "re-run exits 0"                   "$(run)" "0"
ok "new MCP server synced"            "$(jq -r '.mcpServers.graphiti.url' "$P/.claude.json")" "http://g"
ok "pro account kept"                 "$(jq -r '.oauthAccount.emailAddress' "$P/.claude.json")" "pro@example.test"
ok "pro counters kept"                "$(jq -r '.numStartups' "$P/.claude.json")" "3"
before=$(stat -c %i "$P/.claude.json"); run >/dev/null
ok "no change: file not rewritten"    "$(stat -c %i "$P/.claude.json")" "$before"

# A main item that appears later gets linked; a stale link is repointed.
mkdir -p "$M/skills"; ln -sfn "$T/elsewhere" "$P/rules"
run >/dev/null
ok "late item linked"                 "$(readlink "$P/skills")" "$M/skills"
ok "stale link repointed"             "$(readlink "$P/rules")" "$M/rules"

# A real dir in the pro dir is never replaced: warn, exit 1, launch still allowed by caller.
rm "$P/projects"; mkdir "$P/projects"; touch "$P/projects/keep"
ok "real dir: exit 1"                 "$(run)" "1"
ok "real dir: warned"                 "$(grep -c 'left alone' "$T/err")" "1"
ok "real dir: contents kept"          "$([ -f "$P/projects/keep" ] && echo y || echo n)" "y"

echo "claude-pro: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
