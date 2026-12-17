#!/usr/bin/env bash
# Tests for claude-usage-gate.sh (host-tickets #20). Fixture-driven, no network.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$HERE/claude-usage-gate.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n  %s\n' "$1" "$2"; fail=1; }
NOW=$(date +%s)
soon=$(date -u -d '@'$((NOW + 3600)) '+%Y-%m-%dT%H:%M:%S+00:00')
later=$(date -u -d '@'$((NOW + 86400)) '+%Y-%m-%dT%H:%M:%S+00:00')
mk() { # $1 file $2 five_hour % $3 seven_day % $4 locked_reason (json)
  cat > "$1" <<JSON
{"five_hour":{"utilization":$2,"resets_at":"$soon","locked_reason":${4:-null}},
 "seven_day":{"utilization":$3,"resets_at":"$later","locked_reason":null}}
JSON
}
# each case gets its own config dir (= account) and cache root
gate() { # $1 account dir, rest = args; fixture via FX
  CLAUDE_CONFIG_DIR="$T/$1" XDG_CACHE_HOME="$T/cache" USAGE_GATE_FIXTURE="${FX:-}" bash "$S" "${@:2}"
}

mk "$T/ok.json" 40.0 55.0
FX="$T/ok.json" out=$(gate acct-ok); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "under limit: exit 0, silent" || bad "under limit" "rc=$rc out=$out"

mk "$T/99.json" 99.0 99.9
FX="$T/99.json" gate acct-99 >/dev/null; rc=$?
[ "$rc" = 0 ] && ok "99% is not a limit (owner rule: never pause on high usage)" || bad "99%" "rc=$rc"

mk "$T/5h.json" 100.0 30.0
FX="$T/5h.json" out=$(gate acct-5h); rc=$?
[ "$rc" = 75 ] && ok "session at 100%: exit 75" || bad "session limit rc" "rc=$rc"
[[ "$out" == *"paused (limit)"* && "$out" == *"five_hour"* ]] && ok "session limit: says which window" || bad "session limit line" "$out"
f="$T/acct-5h/state/usage-paused"
[ -f "$f" ] && [ "$(jq -r '.resets_at' "$f")" = "$(date -d "$soon" +%s)" ] && ok "pause flag carries resets_at" || bad "pause flag" "$(cat "$f" 2>&1)"

mk "$T/wk.json" 20.0 100.0
FX="$T/wk.json" out=$(gate acct-wk); rc=$?
[ "$rc" = 75 ] && [[ "$out" == *"seven_day"* ]] && ok "weekly at 100%: exit 75" || bad "weekly" "rc=$rc out=$out"

mk "$T/lock.json" 10.0 10.0 '"overage_disabled"'
FX="$T/lock.json" gate acct-lock >/dev/null; rc=$?
[ "$rc" = 75 ] && ok "locked_reason set: exit 75" || bad "locked" "rc=$rc"

# flag still in force → limited with no fetch at all (fixture missing on purpose)
FX="$T/does-not-exist.json" gate acct-5h >/dev/null; rc=$?
[ "$rc" = 75 ] && ok "live pause flag answers without a fetch" || bad "flag no fetch" "rc=$rc"

# expired flag is dropped, then usage decides
mkdir -p "$T/acct-exp/state"
printf '{"resets_at":%s,"why":"old"}' $((NOW - 60)) > "$T/acct-exp/state/usage-paused"
FX="$T/ok.json" gate acct-exp >/dev/null; rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/acct-exp/state/usage-paused" ] && ok "expired flag cleared, run allowed" || bad "expired flag" "rc=$rc"

# accounts are separate: one limited account does not pause the other
FX="$T/ok.json" gate acct-other >/dev/null; rc=$?
[ "$rc" = 0 ] && ok "other account not paused by acct-5h flag" || bad "per-account flag" "rc=$rc"
ls "$T/cache/claude-usage-gate/" | grep -q 'acct-5h' && ls "$T/cache/claude-usage-gate/" | grep -q 'acct-ok' \
  && ok "usage cache keyed per account" || bad "per-account cache" "$(ls "$T/cache/claude-usage-gate/")"

# no creds, no fixture → fail open
FX=""; CLAUDE_CONFIG_DIR="$T/acct-nocreds" XDG_CACHE_HOME="$T/cache" bash "$S" >/dev/null; rc=$?
[ "$rc" = 0 ] && ok "no creds: fail open (exit 0)" || bad "fail open" "rc=$rc"

# --mark from limit text a caller saw; usage API says limited → its resets_at
FX="$T/wk.json" out=$(gate acct-mark --mark "You've hit your weekly limit · resets 4pm (Australia/Perth)"); rc=$?
[ "$rc" = 75 ] && [ "$(jq -r '.resets_at' "$T/acct-mark/state/usage-paused")" = "$(date -d "$later" +%s)" ] \
  && ok "--mark takes resets_at from usage API" || bad "--mark api" "rc=$rc $(cat "$T/acct-mark/state/usage-paused" 2>&1)"
# --mark when API not reachable → 30 min probe window
FX=""; out=$(gate acct-mark2 --mark "hit your session limit"); rc=$?
r=$(jq -r '.resets_at' "$T/acct-mark2/state/usage-paused" 2>/dev/null)
[ "$rc" = 75 ] && [ "$r" -ge $((NOW + 1700)) ] && [ "$r" -le $((NOW + 1900)) ] \
  && ok "--mark with no API: probe again in ~30 min" || bad "--mark fallback" "rc=$rc r=$r"

# --is-limit-text classifier (used by cron-guard + hooks)
for s in "You've hit your weekly limit · resets 4pm (Australia/Perth)" \
         "You've hit your session limit · resets 3am" \
         "Claude AI usage limit reached|1797522976"; do
  bash "$S" --is-limit-text "$s" && ok "limit text: ${s:0:30}" || bad "limit text" "$s"
done
bash "$S" --is-limit-text "Error: connect ECONNREFUSED; rate of change limit" && bad "non-limit text matched" "" || ok "plain error is not limit text"

# --clear
gate acct-5h --clear; [ ! -e "$T/acct-5h/state/usage-paused" ] && ok "--clear drops flag" || bad "--clear" ""

exit $fail
