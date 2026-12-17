#!/usr/bin/env bash
# claude-usage-gate.sh — is this Claude account at its usage limit right now?
# (host-tickets #20)
#
# For automated runs only (cron, hooks, headless `claude -p` callers). When the
# session (five_hour) or weekly (seven_day) window is full, a run would fail
# anyway; the caller skips it, logs "paused (limit)" and tries again later.
# Only a FULL window (100%) or a locked account pauses. High usage never does:
# owner rule 2026-11-24, never slow down because of usage.
#
# Usage:
#   claude-usage-gate.sh                 exit 0 = ok, exit 75 = limited
#                                        (prints one "paused (limit)" line)
#   claude-usage-gate.sh --mark "<text>" a caller saw limit text: set the pause
#                                        flag (resets_at from the usage API,
#                                        else now + 30 min) and exit 75
#   claude-usage-gate.sh --is-limit-text "<text>"   exit 0 when text is the
#                                        CLI's limit message
#   claude-usage-gate.sh --status        print the flag / cached usage
#   claude-usage-gate.sh --clear         drop the pause flag
#
# Per account: flag at $CLAUDE_CONFIG_DIR/state/usage-paused, usage cache at
# ${XDG_CACHE_HOME:-~/.cache}/claude-usage-gate/<config-dir-name>.json, so the
# Pro account (~/.claude-pro) and the main one (~/.claude) never pause each other.
# Fails open: no creds, no network, bad JSON → exit 0.
#
# Env: USAGE_GATE_TTL (cache seconds, default 300), USAGE_GATE_PROBE (seconds a
# --mark without a known reset pauses for, default 1800), USAGE_GATE_FIXTURE
# (JSON file used instead of the API, tests).
set -u
LIMIT_RE="hit your ([a-z0-9-]+ )?limit|usage limit reached|limit reached\|[0-9]{9,}"

CFG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CREDS="$CFG_DIR/.credentials.json"
FLAG="$CFG_DIR/state/usage-paused"
ACCT=$(basename "$CFG_DIR")
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/claude-usage-gate/$ACCT.json"
TTL="${USAGE_GATE_TTL:-300}"
PROBE="${USAGE_GATE_PROBE:-1800}"
URL="https://api.anthropic.com/api/oauth/usage?skip_spend=1"
NOW=$(date +%s)

is_limit_text() { printf '%s' "$1" | grep -qiE "$LIMIT_RE"; }

mode="check"; text=""
case "${1:-}" in
  --is-limit-text) is_limit_text "${2:-}"; exit $? ;;
  --mark) mode="mark"; text="${2:-}" ;;
  --status) mode="status" ;;
  --clear) rm -f "$FLAG"; exit 0 ;;
  "") ;;
  *) echo "claude-usage-gate.sh: unknown arg $1" >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || exit 0

fetch() {  # write $CACHE; return 1 on any failure
  local body
  if [ -n "${USAGE_GATE_FIXTURE:-}" ]; then
    body=$(cat "$USAGE_GATE_FIXTURE" 2>/dev/null) || return 1
  else
    command -v curl >/dev/null 2>&1 || return 1
    [ -r "$CREDS" ] || return 1
    local tok exp
    tok=$(jq -r '.claudeAiOauth.accessToken // empty' "$CREDS" 2>/dev/null)
    exp=$(jq -r '.claudeAiOauth.expiresAt // 0' "$CREDS" 2>/dev/null)
    [ -n "$tok" ] || return 1
    [ "${exp%???}" -gt "$NOW" ] 2>/dev/null || return 1
    body=$(curl -sS -m 8 \
      -H "Authorization: Bearer $tok" \
      -H "anthropic-beta: oauth-2025-04-20" \
      -H "x-app: cli" \
      -H "Content-Type: application/json" \
      "$URL" 2>/dev/null) || return 1
  fi
  printf '%s' "$body" | jq -e '(.five_hour|type=="object") or (.seven_day|type=="object")' >/dev/null 2>&1 || return 1
  mkdir -p "$(dirname "$CACHE")" 2>/dev/null || return 1
  printf '%s' "$body" | jq -c --arg now "$NOW" '{fetched_at: ($now|tonumber), five_hour, seven_day}' \
    > "$CACHE.tmp.$$" 2>/dev/null && mv -f "$CACHE.tmp.$$" "$CACHE"
}

# Which window is full, and when it resets: "<window> <epoch>" or nothing.
limited_window() {
  [ -r "$CACHE" ] || return 1
  jq -r '
    def ts: if . == null then null else (sub("\\.[0-9]+";"") | sub("\\+00:00$";"Z") | fromdateiso8601) end;
    [ ("five_hour","seven_day") as $w | .[$w] | select(type=="object")
      | select((.utilization // 0) >= 100 or .locked_reason != null)
      | {w: $w, r: (.resets_at | ts)} ]
    | sort_by(.r // 0) | last | select(. != null) | "\(.w) \(.r // 0)"' "$CACHE" 2>/dev/null | grep .
}

set_flag() { # $1 resets_at epoch, $2 why
  mkdir -p "$(dirname "$FLAG")" 2>/dev/null || return 0
  jq -cn --argjson r "$1" --arg w "$2" --argjson n "$NOW" '{resets_at: $r, why: $w, set_at: $n}' \
    > "$FLAG.tmp.$$" 2>/dev/null && mv -f "$FLAG.tmp.$$" "$FLAG"
}

say_paused() { # $1 resets_at, $2 why
  printf 'paused (limit): %s [%s] until %s\n' "$2" "$ACCT" "$(date -d "@$1" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || echo "$1")"
}

cache_age() {
  local f; f=$(jq -r '.fetched_at // 0' "$CACHE" 2>/dev/null)
  echo $(( NOW - ${f:-0} ))
}

case "$mode" in
  status)
    [ -r "$FLAG" ] && { printf 'flag: '; cat "$FLAG"; echo; } || echo "flag: none"
    [ -r "$CACHE" ] && jq -c '{fetched_at, five_hour: .five_hour.utilization, seven_day: .seven_day.utilization}' "$CACHE"
    exit 0 ;;
  mark)
    fetch
    if lw=$(limited_window); then set -- $lw; r="$2"; why="$1"; [ "$r" -gt "$NOW" ] 2>/dev/null || r=$((NOW + PROBE))
    else r=$((NOW + PROBE)); why="limit text: $(printf '%s' "$text" | head -1 | cut -c1-80)"; fi
    set_flag "$r" "$why"; say_paused "$r" "$why"; exit 75 ;;
esac

# --- check ---------------------------------------------------------------
if [ -r "$FLAG" ]; then
  r=$(jq -r '.resets_at // 0' "$FLAG" 2>/dev/null)
  if [ "${r:-0}" -gt "$NOW" ] 2>/dev/null; then
    say_paused "$r" "$(jq -r '.why // "flag"' "$FLAG" 2>/dev/null)"; exit 75
  fi
  rm -f "$FLAG"   # window has reset; let usage decide
fi
if [ ! -r "$CACHE" ] || [ "$(cache_age)" -ge "$TTL" ]; then fetch || true; fi
if lw=$(limited_window); then
  set -- $lw
  r="$2"; [ "$r" -gt "$NOW" ] 2>/dev/null || r=$((NOW + PROBE))
  set_flag "$r" "$1"; say_paused "$r" "$1"; exit 75
fi
exit 0
