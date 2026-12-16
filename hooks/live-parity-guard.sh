#!/bin/bash
# PreToolUse hook (Edit|Write|Bash|database MCP) — dev/test config stays like live.
#
# Origin (host-tickets #21, PPS #584, owner 2026-12-15): "we must run like live,
# not change functionality ... tests and dev work should run on near / close
# live setup." An agent tried to get a test green by changing dev config away
# from live (reCAPTCHA keys/types; see magento-recaptcha-guard.sh for that
# family). This hook covers the rest: payment methods, cache backend, session
# storage and any other setting the owner lists.
#
# Baseline: <repo>/.claude/live-parity.json, written by the owner from live:
#   {"paths": {"session/save": "redis", "payment/checkmo/active": "1", ...}}
# Keys are env.php array paths ("session/save", "cache/frontend/default/backend")
# or store config paths ("payment/checkmo/active"; matched in env files under
# system/default/ and in config:set / core_config_data). No baseline file, or
# an unreadable one = no-op. Values: strings; true/false compare as 1/0.
#
# Blocks:
#   Edit/Write app/etc/env*.php or config.php that sets a listed path to a
#     non-live value, or removes a listed path that held the live value (the DB
#     or default would then apply). Moving a value back to live always passes;
#     unrelated edits to a file that is already off-live pass.
#   Bash: config:set / config:store:set of a listed path to a non-live value,
#     config:delete / config:store:delete of a listed path, setup:config:set
#     --session-save / --cache-backend / --page-cache away from live,
#     core_config_data UPDATE/DELETE of a listed path (mysql, db:query, MCP).
#   Any agent change to an existing .claude/live-parity.json (Edit, Write or a
#     shell write). Agents may create a first baseline; changing it is the
#     owner's job. Owner escape: export CLAUDE_LIVE_PARITY_EDIT_ALLOWED=1 before
#     starting claude. There is deliberately no in-session bypass.
#
# Opt out per project: a line `live-parity-guard` in .claude/rules-disable.
# Defensive: no set -e. jq missing / unparseable input → silent no-op.

command -v jq >/dev/null 2>&1 || exit 0
INPUT=$(cat 2>/dev/null)
[ -z "$INPUT" ] && exit 0
TOOL=$(printf '%s' "$INPUT" | jq -r '.tool_name // "Bash"' 2>/dev/null)
[ -n "$TOOL" ] || exit 0

CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
[ -z "$CWD" ] && CWD=$(pwd)
FILE=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty' 2>/dev/null)
case "$FILE" in "") ;; /*) ;; *) FILE="$CWD/$FILE" ;; esac

ROOT_FROM="$CWD"
[ -n "$FILE" ] && ROOT_FROM=$(dirname "$FILE")
ROOT=$(cd "$ROOT_FROM" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)
[ -z "$ROOT" ] && ROOT="$CWD"
if [ -f "$ROOT/.claude/rules-disable" ]; then
  grep -qx 'live-parity-guard' "$ROOT/.claude/rules-disable" 2>/dev/null && exit 0
fi
BASEFILE="$ROOT/.claude/live-parity.json"

lpg_block() {
  {
    echo "BLOCKED by live-parity-guard.sh: this moves dev/test config away from live."
    echo ""
    echo "What tripped: $1"
    echo ""
    echo "Dev and test run like live; never change functional config to get a test"
    echo "green (host-tickets #21, PPS #584). Make the env match live, or STOP and ask"
    echo "the owner. Live values: $BASEFILE (owner-maintained)."
    echo "Do not re-shape this command to evade the guard."
  } >&2
  exit 2
}

# --- the baseline file itself ------------------------------------------------
if [ "${CLAUDE_LIVE_PARITY_EDIT_ALLOWED:-0}" != "1" ]; then
  case "$TOOL" in
    Edit|Write)
      case "$FILE" in
        */.claude/live-parity.json)
          [ -e "$FILE" ] && lpg_block "agent change to the live baseline $FILE (owner edits it)"
          exit 0 ;;
      esac ;;
    Bash)
      CMD0=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null)
      if printf '%s' "$CMD0" | grep -q 'live-parity\.json' && [ -e "$BASEFILE" ]; then
        Q='[^|;&]*live-parity\.json'
        if printf '%s' "$CMD0" | grep -qE "(^|[^-=])>$Q|(^|[[:space:]])tee([[:space:]]+-[a-zA-Z]+)*[[:space:]]$Q|sed[[:space:]]+[^|&]*-i$Q|(^|[[:space:]])(rm|mv|cp|truncate)[[:space:]]$Q|jq[[:space:]][^|;&]*--in-place"; then
          lpg_block "shell write to the live baseline (owner edits it)"
        fi
      fi ;;
  esac
fi

[ -r "$BASEFILE" ] || exit 0
BASE=$(jq -r '.paths // {} | to_entries[] | "\(.key)\t\(.value | tostring)"' "$BASEFILE" 2>/dev/null) || exit 0
[ -n "$BASE" ] || exit 0

# Normalise a value for comparison: PHP-escaped backslashes, true/false.
lpg_norm() {
  local v="$1"
  v="${v//\\\\/\\}"
  case "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" in
    true) v=1 ;; false) v=0 ;;
  esac
  printf '%s' "$v"
}
lpg_live() { printf '%s\n' "$BASE" | awk -F'\t' -v p="$1" '$1==p { sub(/^[^\t]*\t/, ""); print; exit }'; }
lpg_listed() { printf '%s\n' "$BASE" | cut -f1 | grep -qxF "$1"; }

# Flatten a PHP array file to "path<TAB>value" (same tokenizer as
# magento-recaptcha-guard.sh, unfiltered). system/default/ is stripped so
# store config paths line up with the baseline.
lpg_flatten() {
  awk '
    function here(  i, p) { p = ""; for (i = 2; i <= d; i++) p = p (p == "" ? "" : "/") st[i]; return p }
    function emit(p, v) { sub(/^system\/default\//, "", p); print p "\t" v }
    function flush(  p) {
      if (hk && hv) { kids[d]++; p = here(); emit((p == "" ? "" : p "/") k, val) }
      hk = 0; hv = 0; val = ""
    }
    BEGIN { d = 0; hk = 0; hv = 0; inc = 0 }
    {
      s = $0
      while (s != "") {
        if (inc) { i = index(s, "*/"); if (!i) { s = ""; break }; s = substr(s, i + 2); inc = 0; continue }
        c = substr(s, 1, 1); two = substr(s, 1, 2)
        if (c == " " || c == "\t" || c == "\r") { s = substr(s, 2); continue }
        if (two == "/*") { inc = 1; s = substr(s, 3); continue }
        if (two == "//" || c == "#") break
        if (two == "=>") { hk = hv; k = val; hv = 0; val = ""; s = substr(s, 3); continue }
        if (c == "[" || tolower(substr(s, 1, 6)) == "array(") {
          kids[d]++; d++
          st[d] = (hk ? k : "#"); op[d] = (c == "[" ? "[" : "("); kids[d] = 0
          hk = 0; hv = 0; val = ""
          s = substr(s, (c == "[" ? 2 : 7)); continue
        }
        if ((c == "]" && op[d] == "[") || (c == ")" && op[d] == "(")) {
          flush(); if (kids[d] == 0 && d > 1) emit(here(), "")
          d--; s = substr(s, 2); continue
        }
        if (c == ",") { flush(); s = substr(s, 2); continue }
        if (c == "\047" || c == "\"") {
          n = length(s); e = 0
          for (i = 2; i <= n; i++) { x = substr(s, i, 1); if (x == "\\") { i++; continue }; if (x == c) { e = i; break } }
          if (!e) e = n
          val = substr(s, 2, e - 2); hv = 1; s = substr(s, e + 1); continue
        }
        if (match(s, /^[A-Za-z0-9_.:-]+/)) { val = tolower(substr(s, 1, RLENGTH)); if (val == "null") val = ""; hv = 1; s = substr(s, RLENGTH + 1); continue }
        s = substr(s, 2)
      }
    }'
}

# --- Edit / Write env files -------------------------------------------------
if [ "$TOOL" = "Edit" ] || [ "$TOOL" = "Write" ]; then
  case "$FILE" in */app/etc/env*.php|*/app/etc/config.php) ;; *) exit 0 ;; esac
  PRE_FILE="$FILE"; [ -r "$PRE_FILE" ] || PRE_FILE=/dev/null
  if [ "$TOOL" = "Write" ]; then
    POST=$(printf '%s' "$INPUT" | jq -r '.tool_input.content // ""' 2>/dev/null)
  else
    POST=$(printf '%s' "$INPUT" | jq -r --rawfile pre "$PRE_FILE" '
      (.tool_input.old_string // "") as $o | (.tool_input.new_string // "") as $n
      | if $o == "" then $pre
        elif (.tool_input.replace_all // false) then ($pre | split($o) | join($n))
        else ($pre | split($o)) as $p
          | if ($p | length) < 2 then $pre else $p[0] + $n + ($p[1:] | join($o)) end
        end' 2>/dev/null)
  fi
  PRE_FLAT=$(lpg_flatten < "$PRE_FILE")
  POST_FLAT=$(printf '%s\n' "$POST" | lpg_flatten)
  while IFS="$(printf '\t')" read -r P L; do
    [ -n "$P" ] || continue
    L=$(lpg_norm "$L")
    PRE_HAS=0; POST_HAS=0
    PRE_V=$(printf '%s\n' "$PRE_FLAT" | awk -F'\t' -v p="$P" '$1==p { sub(/^[^\t]*\t/, ""); print; f=1; exit } END { exit !f }') && PRE_HAS=1
    POST_V=$(printf '%s\n' "$POST_FLAT" | awk -F'\t' -v p="$P" '$1==p { sub(/^[^\t]*\t/, ""); print; f=1; exit } END { exit !f }') && POST_HAS=1
    PRE_V=$(lpg_norm "$PRE_V"); POST_V=$(lpg_norm "$POST_V")
    [ "$PRE_HAS$PRE_V" = "$POST_HAS$POST_V" ] && continue
    if [ "$POST_HAS" = 0 ]; then
      [ "$PRE_V" = "$L" ] && lpg_block "$(basename "$FILE") removes $P (live: $L); the DB/default would apply"
      continue
    fi
    [ "$POST_V" = "$L" ] || lpg_block "$(basename "$FILE") sets $P = '$POST_V' (live: '$L')"
  done <<EOF
$BASE
EOF
  exit 0
fi

lpg_unquote() { local v="$1"; v="${v%)}"; v="${v#[\'\"]}"; v="${v%[\'\"]}"; printf '%s' "$v"; }

lpg_check_sql() {
  local sql="$1" P L V
  printf '%s' "$sql" | grep -qiE 'core_config_data' || return 0
  while IFS="$(printf '\t')" read -r P L; do
    [ -n "$P" ] || continue
    printf '%s' "$sql" | grep -qF "'$P'" || printf '%s' "$sql" | grep -qF "\"$P\"" || continue
    L=$(lpg_norm "$L")
    if printf '%s' "$sql" | grep -qiE 'delete[[:space:]]+from'; then
      lpg_block "SQL DELETE of $P in core_config_data (live: $L)"
    fi
    if printf '%s' "$sql" | grep -qiE 'update[[:space:]]'; then
      V=$(printf '%s' "$sql" | grep -oiE "set[[:space:]]+\`?value\`?[[:space:]]*=[[:space:]]*('[^']*'|\"[^\"]*\"|[A-Za-z0-9_.-]+)" | head -1 | sed -E 's/^[^=]*=[[:space:]]*//')
      V=$(lpg_norm "$(lpg_unquote "$V")")
      [ "$(printf '%s' "$V" | tr 'A-Z' 'a-z')" = "null" ] && V=""
      [ "$V" = "$L" ] || lpg_block "SQL UPDATE sets $P = '$V' in core_config_data (live: '$L')"
    fi
  done <<EOF
$BASE
EOF
  return 0
}

# --- Database MCP tools -----------------------------------------------------
case "$TOOL" in
  mcp__*)
    SQL=$(printf '%s' "$INPUT" | jq -r '.tool_input.query // .tool_input.sql // .tool_input.statement // ""' 2>/dev/null)
    [ -n "$SQL" ] && lpg_check_sql "$SQL"
    exit 0 ;;
esac

[ "$TOOL" = "Bash" ] || exit 0
CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // .command // ""' 2>/dev/null)
[ -n "$CMD" ] || exit 0

# Command-position walk (same as magento-recaptcha-guard.sh): only a real
# magento invocation counts, so `grep "config:set ..." docs/` passes.
lpg__segment_magento_args() {
  local depth=0 t base
  while [ $# -gt 0 ] && [ $depth -lt 8 ]; do
    t="$1"; t="${t#\(}"
    [ -z "$t" ] && { shift; continue; }
    case "$t" in [A-Za-z_]*=*) shift; continue ;; esac
    base="${t##*/}"
    case "$base" in
      magento|n98-magerun2|n98-magerun2.phar|magerun2|magerun) shift; printf '%s\n' "$*"; return 0 ;;
      php|sudo|time|nice|env|exec|xargs)
        shift; while [ $# -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done
        depth=$((depth+1)); continue ;;
      ddev)
        case "${2:-}" in exec|php) shift 2 ;; magento|magerun|magerun2) shift ;; *) return 1 ;; esac
        depth=$((depth+1)); continue ;;
      *) return 1 ;;
    esac
  done
  return 1
}

lpg_setup_opt() {
  # $1 = option name, $2 = value, $3 = baseline path
  local L v
  lpg_listed "$3" || return 0
  L=$(lpg_norm "$(lpg_live "$3")"); v=$(lpg_unquote "$2")
  printf '%s' "$L" | tr 'A-Z' 'a-z' | grep -qF "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" && [ -n "$v" ] && return 0
  lpg_block "setup:config:set $1=$v (live $3: '$L')"
}

lpg_check_magento() {
  local sub t u path="" val="" have=0 skipnext=0 L
  set -f
  # shellcheck disable=SC2086
  set -- $1
  set +f
  sub="${1:-}"; shift
  case "$sub" in
    config:set|config:store:set|config:delete|config:store:delete)
      for t in "$@"; do
        if [ "$skipnext" = 1 ]; then skipnext=0; continue; fi
        case "$t" in
          --scope|--scope-code|-s|-c) skipnext=1; continue ;;
          -*) continue ;;
        esac
        u=$(lpg_unquote "$t")
        if [ "$have" = 0 ]; then path="$u"; have=1; else val="$u"; have=2; break; fi
      done
      [ -n "$path" ] && lpg_listed "$path" || return 0
      L=$(lpg_norm "$(lpg_live "$path")")
      case "$sub" in
        *delete) lpg_block "$sub $path (live: '$L'); the default would apply" ;;
      esac
      val=$(lpg_norm "$val")
      [ "$have" = 2 ] && [ "$val" = "$L" ] && return 0
      lpg_block "$sub $path '$val' (live: '$L')" ;;
    setup:config:set)
      for t in "$@"; do
        case "$t" in
          --session-save=*) lpg_setup_opt --session-save "${t#*=}" session/save ;;
          --cache-backend=*) lpg_setup_opt --cache-backend "${t#*=}" cache/frontend/default/backend ;;
          --page-cache=*) lpg_setup_opt --page-cache "${t#*=}" cache/frontend/page_cache/backend ;;
        esac
      done ;;
  esac
  return 0
}

while IFS= read -r SEG; do
  [ -n "$SEG" ] || continue
  ARGS=$( set -f; set -- $SEG; lpg__segment_magento_args "$@" )
  [ -n "$ARGS" ] && lpg_check_magento "$ARGS"
done <<EOF
$(printf '%s\n' "$CMD" | sed -E 's/(\|\|)|(&&)|;|\||\$\(/\n/g')
EOF

if printf '%s' "$CMD" | grep -qiE 'mysql|mariadb|db:query|db:console'; then
  lpg_check_sql "$CMD"
fi
exit 0
