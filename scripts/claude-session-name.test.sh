#!/bin/bash
# Tests for scripts/claude-session-name (fleet session naming, Lucas 2026-11-26).
# Run: bash claude-session-name.test.sh

DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/claude-session-name"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REG="$T/sessions"; mkdir -p "$REG" "$T/home/workspace/shop/.ddev" "$T/home/workspace/notes"
printf 'name: shop-dev\ntype: magento2\n' > "$T/home/workspace/shop/.ddev/config.yaml"
export CLAUDE_SESSION_NAME_REGISTRY="$REG" CLAUDE_SESSION_NAME_HOME="$T/home" CLAUDE_SESSION_NAME_ALIVE=all
reg() { printf '{"pid":%s,"name":"%s","pidDomain":"linux:x:pid:[1]"}\n' "$1" "$2" > "$REG/$1.json"; }

# Container: the DDEV project, not the cwd.
c() { CLAUDE_SESSION_NAME_CONTAINER=1 DDEV_PROJECT="$1" "$S" "${@:2}"; }
ok "container uses DDEV project"      "$(c pvcpipesupplies)" "pvcpipesupplies"
ok "container slot"                   "$(c pvcpipesupplies-t1)" "pvcpipesupplies-t1"
ok "container slug lowercases"        "$(c ntotankM1)" "ntotankm1"
ok "DDEV_PROJECT on host is ignored"  "$(CLAUDE_SESSION_NAME_CONTAINER=0 DDEV_PROJECT=shop CLAUDE_SESSION_NAME_CWD="$T/home" "$S")" "host-home"

# Host: the first host session outside ~ claims "host-ops" (Lucas 2026-11-27); ~ is always "host-home".
h() { CLAUDE_SESSION_NAME_CONTAINER=0 CLAUDE_SESSION_NAME_CWD="$1" "$S" "${@:2}"; }
ok "host in ~/workspace claims"       "$(h "$T/home/workspace")" "host-ops"
ok "host in a project claims"         "$(h "$T/home/workspace/shop")" "host-ops"
ok "host in ~ never claims"           "$(h "$T/home")" "host-home"
ok "container without project never claims" "$(CLAUDE_SESSION_NAME_CONTAINER=1 CLAUDE_SESSION_NAME_CWD="$T/home/workspace/notes" "$S")" "host-notes"

# Once host-ops is live: ~/workspace is host-workspace, elsewhere host-<project>.
reg 100 host-ops
ok "host in ~/workspace, ops taken"   "$(h "$T/home/workspace")" "host-workspace"
ok "host in a ddev project"           "$(h "$T/home/workspace/shop")" "host-shop-dev"
ok "host in a plain dir"              "$(h "$T/home/workspace/notes")" "host-notes"
ok "host in ~, ops taken"             "$(h "$T/home")" "host-home"
rm "$REG/100.json"

# Duplicates: first free -N.
reg 101 pvcpipesupplies
ok "duplicate gets -2"                "$(c pvcpipesupplies)" "pvcpipesupplies-2"
reg 102 pvcpipesupplies-2
ok "next duplicate gets -3"           "$(c pvcpipesupplies)" "pvcpipesupplies-3"
rm "$REG/101.json"
ok "freed base is reused"             "$(c pvcpipesupplies)" "pvcpipesupplies"
ok "dead entries ignored (ALIVE=none)" "$(CLAUDE_SESSION_NAME_ALIVE=none c pvcpipesupplies-2)" "pvcpipesupplies-2"
reg 103 host-ops
reg 104 host-workspace
ok "host duplicate"                   "$(h "$T/home/workspace")" "host-workspace-2"
ok "never host-ops-2"                 "$(h "$T/home/workspace/shop")" "host-shop-dev"

# Second account (scripts/claude-pro, Lucas 2026-12-07): prefix swaps "host"; its role is
# pro-claude, the research desk (Lucas 2026-12-08), never host-ops.
rm -f "$REG"/*.json
p() { CLAUDE_SESSION_NAME_PREFIX=pro h "$@"; }
ok "pro claims pro-claude"            "$(p "$T/home/workspace")" "pro-claude"
ok "pro in a project claims"          "$(p "$T/home/workspace/shop")" "pro-claude"
ok "pro in ~ never claims"            "$(p "$T/home")" "pro-home"
reg 106 pro-claude
ok "pro, desk taken: never host-ops"  "$(p "$T/home/workspace")" "pro-workspace"
ok "pro in a ddev project"            "$(p "$T/home/workspace/shop")" "pro-shop-dev"
ok "never pro-claude-2"               "$(p "$T/home/workspace/notes")" "pro-notes"
reg 105 pro-workspace
ok "pro duplicate"                    "$(p "$T/home/workspace")" "pro-workspace-2"
ok "host still claims beside pro"     "$(h "$T/home/workspace")" "host-ops"
rm "$REG/106.json"; reg 107 host-ops
ok "host never takes pro-claude"      "$(h "$T/home/workspace/shop")" "host-shop-dev"
ok "other prefix has no role"         "$(CLAUDE_SESSION_NAME_PREFIX=lab h "$T/home/workspace")" "lab-workspace"
ok "container ignores prefix"         "$(CLAUDE_SESSION_NAME_PREFIX=pro c lcd)" "lcd"
ok "empty prefix = host"              "$(CLAUDE_SESSION_NAME_PREFIX= h "$T/home")" "host-home"
rm -f "$REG"/*.json

# No name: the launch names itself or is not an interactive session.
ok "-p prints nothing"                "$(c lcd -p hello)" ""
ok "--print prints nothing"           "$(c lcd --print)" ""
ok "-n prints nothing"                "$(c lcd -n mine)" ""
ok "--name=x prints nothing"          "$(c lcd --name=mine)" ""
ok "subcommand plugin"                "$(c lcd plugin update x)" ""
ok "subcommand after value option"    "$(c lcd --mcp-config /x/mcp.json mcp list)" ""
ok "--version prints nothing"         "$(c lcd --version)" ""
ok "opening prompt still named"       "$(c lcd 'fix the grid')" "lcd"
ok "value option then prompt named"   "$(c lcd --model opus 'go')" "lcd"
ok "resume still named"               "$(c lcd --resume)" "lcd"

# Liveness against /proc: an entry in this namespace whose pid is gone is stale.
NS=$(readlink /proc/self/ns/pid | grep -o '[0-9]\+')
printf '{"pid":999999999,"name":"ghost","pidDomain":"linux:x:pid:[%s]"}\n' "$NS" > "$REG/999999999.json"
printf '{"pid":%s,"name":"alive","pidDomain":"linux:x:pid:[%s]"}\n' "$$" "$NS" > "$REG/$$.json"
printf '{"pid":5,"name":"elsewhere","pidDomain":"linux:x:pid:[1]"}\n' > "$REG/5.json"
ok "stale same-ns entry is free"      "$(CLAUDE_SESSION_NAME_ALIVE= c ghost)" "ghost"
ok "live same-ns entry is taken"      "$(CLAUDE_SESSION_NAME_ALIVE= c alive)" "alive-2"
ok "unseen namespace counts as live"  "$(CLAUDE_SESSION_NAME_ALIVE= c elsewhere)" "elsewhere-2"

echo "claude-session-name: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
