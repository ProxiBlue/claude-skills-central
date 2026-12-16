#!/usr/bin/env bash
# build-profiles.sh — derive per-stack Claude Code config from the fleet masters.
#
# Masters (unchanged, still mounted by every Magento project):
#   settings.json         -> profiles/<stack>/settings.json
#   mcps/.mcp.json        -> profiles/<stack>/mcp.json
# Hand-written per stack (never generated): profiles/<stack>/CLAUDE.md, rules-disable.
#
# Why derive instead of copy: hooks are added to the master settings.json; a
# hand-copied python settings.json would silently miss every new guard. Re-run
# this after ANY edit to settings.json or mcps/.mcp.json (fleet-drift-check
# flags a stale profile via --check).
#
# Usage: build-profiles.sh            # write all profiles
#        build-profiles.sh --check    # exit 1 if any generated file is stale
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SETTINGS="$ROOT/settings.json"
MCP="$ROOT/mcps/.mcp.json"
CHECK=0; [ "${1:-}" = "--check" ] && CHECK=1
command -v jq >/dev/null || { echo "build-profiles: jq required" >&2; exit 2; }

# Hooks that only make sense on Magento/PHP. Matched on the script basename.
PY_DROP_HOOKS='magento-generated-clear-guard|magento-static-analysis-guard|magento-config-dump-guard|magento-recaptcha-guard|live-parity-guard|php-debug-guard|perf-gate|suite-inflight-guard'
# Permission entries that are Magento/PHP/one-off project cruft.
PY_DROP_ALLOW='bin/magento|magento2-dev|composer|vendor/bin|(^|[( ])php[ :]|ddev exec php|mysql|n98-magerun|mcp__database__|context-please|xmllint|aheadworks|magefan|hyva|ntotank|uptimerobot|status-check-hook|rm -rf (/var/www/html/)?(var|pub|generated)/|Business-Intelligence|SYNTHFLOW|\$dir/composer'
# Python-only permission additions live in a data file so this script never
# contains test-runner command text (test-run-shape-guard treats that as a wrapper).
PY_ADD_ALLOW="$(cat "$ROOT/profiles/python/allow-extra.json")"
# memory MCP is gone from the master (0 calls fleet-wide in 30 days; Graphiti + file memory cover it). host-tickets #12.
PY_DROP_MCP='["database","magento2-dev","magento2-lsp","bricklayer","magento-standards","xdebug","pb-codegraph","logs-uat","buddy"]'
# claude.ai account connectors the python projects never use. Not in any .mcp.json, so only
# deniedMcpServers (by display name) keeps them out. host-tickets #12. Claude Docs stays.
PY_DENY_CONNECTORS='[{"serverName":"claude.ai Xero"},{"serverName":"claude.ai Gmail"},{"serverName":"claude.ai Google Drive"},{"serverName":"claude.ai Google Calendar"}]'

gen_python_settings() {
  jq --arg drop "$PY_DROP_HOOKS" --arg dropAllow "$PY_DROP_ALLOW" --argjson add "$PY_ADD_ALLOW" \
     --argjson dropMcp "$PY_DROP_MCP" --argjson deny "$PY_DENY_CONNECTORS" '
    .hooks |= with_entries(.value |= map(
        .hooks |= map(select((.command // "") | test("/(" + $drop + ")\\.(sh|py)") | not))
      | select((.hooks | length) > 0)))
    | .hooks |= with_entries(select((.value | length) > 0))
    | .permissions.allow = ([.permissions.allow[] | select(test($dropAllow) | not)] + $add | unique)
    | .permissions.deny = [.permissions.deny[]? | select(test("magento|composer|php") | not)]
    | .enabledMcpjsonServers = [.enabledMcpjsonServers[]? | select(. as $s | $dropMcp | index($s) | not)]
    | .mcpServers = ((.mcpServers // {}) | del(.database, ."magento2-dev"))
    | .deniedMcpServers = (((.deniedMcpServers // []) + $deny) | unique)
    | .autoApproveTools = [.autoApproveTools[]? | select(test("composer|magento|database") | not)]
    | .autoMode.allow = [.autoMode.allow[]? | select(test("Magento") | not)]
    | .enabledPlugins = ((.enabledPlugins // {}) | del(."pb-hcf-playwright-tdd@pb-hcf-playwright-tdd"))
    | .enabledPlugins["cc-plugin-easel@builtin"] = false
    | .env.PB_STACK = "python"
  ' "$SETTINGS"
}

gen_python_mcp() {
  # profiles/python/mcp-overrides.json: per-server fields the python profile keeps
  # (e.g. a pdftovec-specific logs-prod description), merged over the master entry.
  jq --argjson drop "$PY_DROP_MCP" --argjson ov "$(cat "$ROOT/profiles/python/mcp-overrides.json")" '
    .mcpServers |= with_entries(select(.key as $k | $drop | index($k) | not))
    | .mcpServers |= (. * $ov)
    | .mcpServers["mcp-debugger"] = {
        "command": "npx",
        "args": ["-y", "@debugmcp/mcp-debugger@0.25", "stdio"],
        "description": "Step-through debugging over DAP (Python via debugpy). Twin of the Magento xdebug MCP. Launch: create_debug_session(language=python) + start_debugging(script). Attach to uvicorn: run it under `python -m debugpy --listen 5678` then attach on 127.0.0.1:5678. See .claude/rules/reference/python-debugging.md."
      }
  ' "$MCP"
}

# Drupal: PHP stack, so php-debug-guard / perf-gate / composer / vendor/bin / mysql stay;
# only Magento-specific guards, permissions and MCPs go.
DR_DROP_HOOKS='magento-generated-clear-guard|magento-static-analysis-guard|magento-config-dump-guard|magento-recaptcha-guard|live-parity-guard|suite-inflight-guard|python-debug-guard'
DR_DROP_ALLOW='bin/magento|magento2-dev|n98-magerun|context-please|aheadworks|magefan|hyva|ntotank|uptimerobot|status-check-hook|rm -rf (/var/www/html/)?(var|pub|generated)/|Business-Intelligence|SYNTHFLOW'
DR_ADD_ALLOW="$(cat "$ROOT/profiles/drupal/allow-extra.json")"
DR_DROP_MCP='["magento2-dev","magento2-lsp","bricklayer","magento-standards","pb-codegraph","logs-uat","logs-prod","buddy"]'

gen_drupal_settings() {
  jq --arg drop "$DR_DROP_HOOKS" --arg dropAllow "$DR_DROP_ALLOW" --argjson add "$DR_ADD_ALLOW" '
    .hooks |= with_entries(.value |= map(
        .hooks |= map(select((.command // "") | test("/(" + $drop + ")\\.(sh|py)") | not))
      | select((.hooks | length) > 0)))
    | .hooks |= with_entries(select((.value | length) > 0))
    | .permissions.allow = ([.permissions.allow[] | select(test($dropAllow) | not)] + $add | unique)
    | .permissions.deny = [.permissions.deny[]? | select(test("magento") | not)]
    | .enabledMcpjsonServers = [.enabledMcpjsonServers[]? | select(. != "magento2-dev")]
    | .mcpServers = ((.mcpServers // {}) | del(."magento2-dev"))
    | .autoApproveTools = [.autoApproveTools[]? | select(test("magento") | not)]
    | .autoMode.allow = [.autoMode.allow[]? | select(test("Magento") | not)]
    | .enabledPlugins = ((.enabledPlugins // {}) | del(."pb-hcf-playwright-tdd@pb-hcf-playwright-tdd"))
    | .env.PB_STACK = "drupal"
  ' "$SETTINGS"
}

gen_drupal_mcp() {
  jq --argjson drop "$DR_DROP_MCP" '
    .mcpServers |= with_entries(select(.key as $k | $drop | index($k) | not))
  ' "$MCP"
}

# Node / TypeScript: no PHP or Python, so drop both stacks' guards; keep tsc-edit-check,
# playwright-trace-guard, test-gate etc. buddy MCP stays (node projects may deploy via Buddy).
NO_DROP_HOOKS="$PY_DROP_HOOKS|python-debug-guard"
NO_DROP_ALLOW="$PY_DROP_ALLOW"
NO_ADD_ALLOW="$(cat "$ROOT/profiles/node/allow-extra.json")"
NO_DROP_MCP='["database","magento2-dev","magento2-lsp","bricklayer","magento-standards","xdebug","pb-codegraph","logs-uat","logs-prod"]'

gen_node_settings() {
  jq --arg drop "$NO_DROP_HOOKS" --arg dropAllow "$NO_DROP_ALLOW" --argjson add "$NO_ADD_ALLOW" '
    .hooks |= with_entries(.value |= map(
        .hooks |= map(select((.command // "") | test("/(" + $drop + ")\\.(sh|py)") | not))
      | select((.hooks | length) > 0)))
    | .hooks |= with_entries(select((.value | length) > 0))
    | .permissions.allow = ([.permissions.allow[] | select(test($dropAllow) | not)] + $add | unique)
    | .permissions.deny = [.permissions.deny[]? | select(test("magento|composer|php") | not)]
    | .enabledMcpjsonServers = [.enabledMcpjsonServers[]? | select(. != "database" and . != "magento2-dev")]
    | .mcpServers = ((.mcpServers // {}) | del(.database, ."magento2-dev"))
    | .autoApproveTools = [.autoApproveTools[]? | select(test("composer|magento|database") | not)]
    | .autoMode.allow = [.autoMode.allow[]? | select(test("Magento") | not)]
    | .enabledPlugins = ((.enabledPlugins // {}) | del(."pb-hcf-playwright-tdd@pb-hcf-playwright-tdd"))
    | .env.PB_STACK = "node"
  ' "$SETTINGS"
}

gen_node_mcp() {
  jq --argjson drop "$NO_DROP_MCP" '
    .mcpServers |= with_entries(select(.key as $k | $drop | index($k) | not))
  ' "$MCP"
}

emit() { # emit <target> <content-producing fn>
  local target="$1" tmp; tmp="$(mktemp)"
  "$2" > "$tmp"
  jq empty "$tmp"
  if [ "$CHECK" = 1 ]; then
    if ! cmp -s "$tmp" "$target"; then echo "STALE: $target (run scripts/build-profiles.sh)"; rm -f "$tmp"; return 1; fi
    rm -f "$tmp"; return 0
  fi
  if cmp -s "$tmp" "$target"; then rm -f "$tmp"; echo "unchanged $target"; return 0; fi
  # Write IN PLACE when the target exists: running containers single-file bind-mount
  # these by inode, and mv would orphan their view until the next ddev restart.
  if [ -f "$target" ]; then cat "$tmp" > "$target"; rm -f "$tmp"; else mv "$tmp" "$target"; fi
  chmod 644 "$target"; echo "wrote $target"
}

rc=0
emit "$ROOT/profiles/python/settings.json" gen_python_settings || rc=1
emit "$ROOT/profiles/python/mcp.json"      gen_python_mcp      || rc=1
emit "$ROOT/profiles/drupal/settings.json" gen_drupal_settings || rc=1
emit "$ROOT/profiles/drupal/mcp.json"      gen_drupal_mcp      || rc=1
emit "$ROOT/profiles/node/settings.json"   gen_node_settings   || rc=1
emit "$ROOT/profiles/node/mcp.json"        gen_node_mcp        || rc=1
exit $rc
