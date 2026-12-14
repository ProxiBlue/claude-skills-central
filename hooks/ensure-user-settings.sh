#!/bin/bash
# DDEV post-start (called from sync-plugin-marketplaces.sh, which every project runs):
# fleet defaults that Claude Code only honours at USER scope, merged into the
# container's ~/.claude/settings.json (= /var/www/html/.ddev/claude-code/.claude/settings.json).
#
# Lucas 2026-12-03 made Remote Control + push standard; 2026-12-08 both turned off.
#   remoteControlAtStartup: false - no bridge per session; one "ideas" server only (Lucas 2026-12-08)
#   agentPushNotifEnabled:  false - no phone pushes (Lucas 2026-12-08: too intrusive)
#
# Why not the fleet settings.json: containers mount it at PROJECT scope
# (/var/www/html/.claude/settings.json). Project and local settings can only switch
# Remote Control off, never on (verified in the 2.1.321 binary: "repo-scoped settings
# cannot enable Remote Control; set it at user scope"). And project scope outranks user
# scope, so a fleet agentPushNotifEnabled there would override a /config "off".
#
# A key is set only when absent, so an explicit false (turned off in /config) is kept.
# Writes in place (keeps the inode). Never fails ddev start.

command -v jq >/dev/null 2>&1 || exit 0

F="$HOME/.claude/settings.json"
# 2026-12-08 Lucas: push was too intrusive away from the PC ("constant stream of option reminders"). Off.
DEFAULTS='{"remoteControlAtStartup": false, "agentPushNotifEnabled": false}'

mkdir -p "$HOME/.claude" 2>/dev/null || exit 0
[ -s "$F" ] || { echo '{}' > "$F"; } 2>/dev/null || exit 0
jq -e 'type == "object"' "$F" >/dev/null 2>&1 || exit 0

NEW=$(jq --argjson d "$DEFAULTS" '$d + .' "$F" 2>/dev/null) || exit 0
[ "$NEW" = "$(jq . "$F")" ] && exit 0
{ printf '%s\n' "$NEW" > "$F"; } 2>/dev/null || exit 0
exit 0
