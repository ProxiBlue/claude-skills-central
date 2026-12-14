#!/usr/bin/env bash
# claude-credit-expiry-check.sh — warn before Claude credits expire unused.
#
# Owner request (Lucas, 2026-11-27): free/promotional Claude API credits kept expiring
# without being used. Anthropic has no API that lists credit grants or their expiry
# dates (the Admin API reports usage and cost only; the claude.ai usage endpoint shows
# subscription extra-usage spend, not grants), so the grants are recorded in a small
# JSON file, read from the Console's Billing page (by Lucas, or by Claude through
# Claude in Chrome when asked), and this script warns from it.
#
# Usage:
#   --line              one short statusline token when a grant expires within
#                       CREDIT_WARN_DAYS (default 7), else nothing
#   --startup           SessionStart hook: systemMessage + additionalContext JSON
#   --notify            daily monitor job: "EXPIRING: …" lines (monitor alerts on them)
#   --list              every grant with days left
#   --add --amount N --currency C --expires YYYY-MM-DD [--where console|claude.ai]
#         [--label TEXT] [--remaining N]      record a grant
#   --used ID           mark a grant used up (no more warnings)
#
# Grants file (CLAUDE_CREDITS_FILE, default ~/.config/claude-credits/grants.json):
#   [{"id":"g1","where":"console","label":"…","amount":50,"currency":"USD",
#     "remaining":50,"expires_at":"2026-12-04","status":"active","note":"…"}]
#
# Env (tests): CREDIT_NOW (epoch seconds), CLAUDE_CREDITS_FILE, CREDIT_WARN_DAYS.
set -u
command -v jq >/dev/null 2>&1 || exit 0

FILE="${CLAUDE_CREDITS_FILE:-$HOME/.config/claude-credits/grants.json}"
WARN_DAYS="${CREDIT_WARN_DAYS:-7}"
NOW="${CREDIT_NOW:-$(date +%s)}"
USE_HINT="Use them before they lapse: run the next focus panel's Claude panelists on the API (pb-paperclip scripts/apply_focus_panel.py, adapter claude_api), or move batch/eval/ingest jobs onto the API key of the org that holds the credit."

mode="--line"
amount=""; currency="USD"; expires=""; where="console"; label=""; remaining=""; used_id=""
while [ $# -gt 0 ]; do
  case "$1" in
    --line|--startup|--notify|--list|--add) mode="$1" ;;
    --used) mode="--used"; used_id="${2:-}"; shift ;;
    --amount) amount="${2:-}"; shift ;;
    --currency) currency="${2:-}"; shift ;;
    --expires) expires="${2:-}"; shift ;;
    --where) where="${2:-}"; shift ;;
    --label) label="${2:-}"; shift ;;
    --remaining) remaining="${2:-}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

ensure_file() {
  mkdir -p "$(dirname "$FILE")"
  [ -s "$FILE" ] || echo '[]' > "$FILE"
}

if [ "$mode" = "--add" ]; then
  [ -n "$amount" ] && [ -n "$expires" ] || { echo "--add needs --amount and --expires" >&2; exit 2; }
  date -d "$expires" +%s >/dev/null 2>&1 || { echo "bad --expires date: $expires" >&2; exit 2; }
  ensure_file
  id="g$(date +%Y%m%d%H%M%S)"
  tmp=$(mktemp)
  jq --arg id "$id" --arg where "$where" --arg label "$label" --argjson amount "$amount" \
     --arg currency "$currency" --arg exp "$expires" --arg rem "$remaining" \
     '. + [{id:$id, where:$where, label:$label, amount:$amount, currency:$currency,
            remaining:(if $rem=="" then $amount else ($rem|tonumber) end),
            expires_at:$exp, status:"active"}]' "$FILE" > "$tmp" && mv "$tmp" "$FILE"
  echo "added $id: $amount $currency ($where) expires $expires"
  exit 0
fi

if [ "$mode" = "--used" ]; then
  [ -f "$FILE" ] || { echo "no grants file: $FILE" >&2; exit 2; }
  jq -e --arg id "$used_id" 'any(.[]; .id == $id)' "$FILE" >/dev/null || { echo "no grant $used_id" >&2; exit 2; }
  tmp=$(mktemp)
  jq --arg id "$used_id" 'map(if .id == $id then .status = "used" | .remaining = 0 else . end)' "$FILE" > "$tmp" && mv "$tmp" "$FILE"
  echo "marked $used_id used"
  exit 0
fi

# Read-only modes from here. No file or bad JSON: say nothing (statusline/startup) or note it.
if [ ! -f "$FILE" ] || ! jq -e 'type == "array"' "$FILE" >/dev/null 2>&1; then
  case "$mode" in
    --notify|--list) echo "no grants recorded ($FILE); add one with --add" ;;
  esac
  exit 0
fi

# Each grant with its expiry epoch (end of the expiry day when only a date is given) and days left.
# A date-only expiry means the end of that day in local time; an ISO time with Z is UTC.
OFFSET=$(date +%z | awk '{s=substr($0,1,1)=="-"?-1:1; print s*(substr($0,2,2)*3600+substr($0,4,2)*60)}')
rows=$(jq -c --argjson now "$NOW" --argjson off "$OFFSET" '
  def exp_ts: (if test("T") then (sub("\\.[0-9]+";"") | sub("Z$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime)
               else (strptime("%Y-%m-%d") | mktime + 86399 - $off) end);
  .[] | select((.status // "active") == "active")
      | select(((.remaining // .amount) // 0) > 0)
      | . + {exp: (.expires_at | exp_ts)}
      | . + {days: (((.exp - $now) / 86400) | floor)}' "$FILE" 2>/dev/null) || exit 0

soon=$(printf '%s\n' "$rows" | jq -c --argjson w "$WARN_DAYS" --argjson now "$NOW" \
  'select(.exp > $now and .days < $w)' 2>/dev/null | jq -s -c 'sort_by(.exp)')
n=$(printf '%s' "$soon" | jq 'length')

fmt() {  # one grant -> "50 USD console credit (label) expires Fri 4 Dec, in 6 days"
  jq -r '"\(.remaining // .amount) \(.currency) \(.where) credit\(if (.label // "") != "" then " (" + .label + ")" else "" end) expires \(.exp | strflocaltime("%a %-d %b")), \(if .days < 1 then "today" elif .days == 1 then "in 1 day" else "in \(.days) days" end)"'
}

case "$mode" in
  --line)
    [ "$n" -gt 0 ] || exit 0
    first=$(printf '%s' "$soon" | jq -c '.[0]')
    if [ "$n" -eq 1 ]; then
      printf '⚠ %s' "$(printf '%s' "$first" | jq -r '"\(.remaining // .amount) \(.currency) credit exp \(.exp | strflocaltime("%-d %b"))"')"
    else
      printf '⚠ %s credits expiring · first %s' "$n" "$(printf '%s' "$first" | jq -r '.exp | strflocaltime("%-d %b")')"
    fi ;;
  --startup)
    [ "$n" -gt 0 ] || exit 0
    list=$(printf '%s' "$soon" | jq -c '.[]' | fmt | paste -sd ';' | sed 's/;/; /g')
    msg="Claude credits about to expire unused: $list. $USE_HINT"
    jq -n --arg m "$msg" '{systemMessage: $m,
      hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: ("[credit-expiry] " + $m + " Remind the user early in the session; do not move work onto the API without their go-ahead.")}}' ;;
  --notify)
    if [ "$n" -gt 0 ]; then
      printf '%s' "$soon" | jq -c '.[]' | fmt | sed 's/^/EXPIRING: /'
      echo "$USE_HINT"
    else
      echo "OK: no active credit expires within $WARN_DAYS days ($(printf '%s\n' "$rows" | grep -c . ) active grant(s) recorded)"
    fi ;;
  --list)
    live=$(printf '%s\n' "$rows" | jq -c --argjson now "$NOW" 'select(.exp > $now)' 2>/dev/null)
    printf '%s\n' "$live" | grep -q . || { echo "no active grants"; exit 0; }
    printf '%s\n' "$live" | jq -s -c 'sort_by(.exp) | .[]' | while IFS= read -r g; do
      printf '%s  %s\n' "$(printf '%s' "$g" | jq -r '.id')" "$(printf '%s' "$g" | fmt)"
    done ;;
esac
exit 0
