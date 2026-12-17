#!/usr/bin/env bash
# Tests for cron-guard.sh usage-limit handling (host-tickets #20).
# Runs a copy of cron-guard.sh next to the real claude-usage-gate.sh and a stub
# notify-lib.sh that records alerts to a file.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n  %s\n' "$1" "$2"; fail=1; }

D="$T/scripts"; mkdir -p "$D" "$T/bin" "$T/home"
cp "$HERE/cron-guard.sh" "$HERE/claude-usage-gate.sh" "$D/"
cat > "$D/notify-lib.sh" <<'SH'
notify_alert() { printf '%s|%s\n' "$1" "$2" >> "$ALERTS"; }
SH
export ALERTS="$T/alerts"
# fake claude: records it ran, prints $FAKE_OUT, exits $FAKE_RC
cat > "$T/bin/claude" <<'SH'
#!/bin/sh
echo ran >> "$RAN"
printf '%s\n' "${FAKE_OUT:-}"
exit "${FAKE_RC:-0}"
SH
chmod +x "$T/bin/claude"
export RAN="$T/ran"
NOW=$(date +%s)
soon=$(date -u -d "@$((NOW + 3600))" '+%Y-%m-%dT%H:%M:%S+00:00')
printf '{"five_hour":{"utilization":100.0,"resets_at":"%s"},"seven_day":{"utilization":20.0,"resets_at":"%s"}}' "$soon" "$soon" > "$T/full.json"
printf '{"five_hour":{"utilization":10.0,"resets_at":"%s"},"seven_day":{"utilization":20.0,"resets_at":"%s"}}' "$soon" "$soon" > "$T/free.json"

guard() { # $1 account, $2 fixture, rest = job + command
  local a="$1" fx="$2"; shift 2
  rm -f "$RAN" "$ALERTS"
  HOME="$T/home" CLAUDE_CONFIG_DIR="$T/$a" XDG_CACHE_HOME="$T/cache" USAGE_GATE_FIXTURE="$fx" \
    COOLDOWN=0 bash "$D/cron-guard.sh" "$@"
}

# 1. claude job, account full → skipped, rc 0, no alert, "paused (limit)" logged
out=$(guard full "$T/full.json" tick "$T/bin/claude" -p hi); rc=$?
[ "$rc" = 0 ] && ok "limited claude job: rc 0" || bad "limited rc" "rc=$rc"
[ ! -e "$RAN" ] && ok "limited claude job: command not run" || bad "limited ran" "ran anyway"
[[ "$out" == *"tick paused (limit)"* ]] && ok "limited: 'paused (limit)' line" || bad "limited line" "$out"
[ ! -e "$ALERTS" ] && ok "limited: no alert" || bad "limited alert" "$(cat "$ALERTS")"

# 2. claude job, account free → runs normally
out=$(guard free "$T/free.json" tick "$T/bin/claude" -p hi); rc=$?
[ "$rc" = 0 ] && [ -e "$RAN" ] && ok "free claude job runs" || bad "free run" "rc=$rc"

# 3. non-claude job is never gated
out=$(guard full "$T/full.json" backup /bin/echo hello); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *hello* ]] && ok "non-claude job not gated" || bad "non-claude" "rc=$rc out=$out"

# 4. opt-in gate for a wrapper script that calls claude inside
out=$(CRON_GUARD_USAGE_GATE=1 guard full2 "$T/full.json" host-tick /bin/echo wrapped); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"paused (limit)"* && "$out" != *wrapped* ]] && ok "CRON_GUARD_USAGE_GATE=1 gates a wrapper" || bad "opt-in gate" "rc=$rc out=$out"

# 5. job fails WITH limit text (gate was clear when it started) → no alert, rc 0, flag set
out=$(FAKE_OUT="You've hit your weekly limit · resets 4pm (Australia/Perth)" FAKE_RC=1 \
  guard hit "" upgrade "$T/bin/claude" -p x); rc=$?
[ "$rc" = 0 ] && ok "limit-text failure: rc 0" || bad "limit-text rc" "rc=$rc"
[ ! -e "$ALERTS" ] && ok "limit-text failure: no alert" || bad "limit-text alert" "$(cat "$ALERTS")"
[[ "$out" == *"upgrade paused (limit)"* ]] && ok "limit-text failure: 'paused (limit)' line" || bad "limit-text line" "$out"
[ -f "$T/hit/state/usage-paused" ] && ok "limit-text failure: pause flag set" || bad "limit-text flag" "no flag"
# next run of any claude job on that account is skipped by the flag
out=$(guard hit "" upgrade "$T/bin/claude" -p x); rc=$?
[ ! -e "$RAN" ] && [ "$rc" = 0 ] && ok "flag skips the next run" || bad "flag skip" "rc=$rc"

# 6. ordinary failure still alerts with its rc
out=$(FAKE_OUT="boom" FAKE_RC=3 guard free "$T/free.json" tick "$T/bin/claude" -p hi); rc=$?
[ "$rc" = 3 ] && grep -q 'cron: tick failed (rc=3)' "$ALERTS" 2>/dev/null && ok "plain failure alerts" || bad "plain failure" "rc=$rc alerts=$(cat "$ALERTS" 2>&1)"

# 7. CRON_GUARD_USAGE_GATE=0 turns the gate off even for claude
out=$(CRON_GUARD_USAGE_GATE=0 guard full3 "$T/full.json" tick "$T/bin/claude" -p hi); rc=$?
[ -e "$RAN" ] && ok "CRON_GUARD_USAGE_GATE=0 disables gate" || bad "gate off" "rc=$rc out=$out"

exit $fail
