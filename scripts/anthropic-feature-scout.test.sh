#!/bin/bash
# Deterministic tests for anthropic-feature-scout.py: parse, filter, seed, diff.
# Fixtures only (SCOUT_FIXTURE_DIR), no network, no AI (--no-ai), no chatroom (--no-post).
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FX="$T/fx"; mkdir -p "$FX"
export SCOUT_FIXTURE_DIR="$FX" SCOUT_STATE_DIR="$T/state"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want $3, got $2)"; fi; }
run() { python3 "$DIR/anthropic-feature-scout.py" --no-ai --no-post 2>&1; }
count() { printf '%s\n' "$1" | sed -n 's/.*new entries: \([0-9]*\).*/\1/p' | head -1; }

RECENT=$(date -d '-3 days' '+%B %-d, %Y'); OLD=$(date -d '-60 days' '+%B %-d, %Y')
cat > "$FX/claude-code.txt" <<'EOF'
# Changelog

## 2.1.2

- Added a shiny hook event
- Fixed a crash
- Added `foo` to the Claude apps gateway
- Windows: Added a tray icon

## 2.1.1

- Added remote control for workers
EOF
cat > "$FX/agent-sdk-py.txt" <<'EOF'
## 0.2.2

### New Features

- **`on_failure` for HookMatcher**: blocks on crash

### Internal/Other Changes

- Updated bundled Claude CLI
EOF
cat > "$FX/api-notes.txt" <<EOF
### $RECENT

* We've launched a new tool in beta
* A fix is live for an undercount

### $OLD

* Ancient feature
EOF
# claude.com/changelog markup (2026-12: support.claude.com release notes 302 here)
RECENT_S=$(date -d '-2 days' '+%b %-d, %Y'); OLD_S=$(date -d '-60 days' '+%b %-d, %Y')
cat > "$FX/apps-changelog.txt" <<EOF
<section data-day=""><div data-when=""><i></i><span>$RECENT_S</span></div><div>
<article class="x" data-post=""><div><span class="d">$RECENT_S</span><h2 class="h"><a href="/changelog/projects-message">Projects can now message each other</a></h2><div><p class="b">You can now let one project message &amp; ask another.</p></div></div></article>
<article data-post=""><div><span>$RECENT_S</span><h2><a href="/changelog/ios-widget">New lock screen widget on iOS</a></h2><div><p>Pin a chat.</p></div></div></article>
</div></section>
<section data-day=""><div data-when=""><span>$OLD_S</span></div>
<article data-post=""><div><span>$OLD_S</span><h2><a href="/changelog/ancient">Ancient apps thing</a></h2><div><p>Old.</p></div></div></article>
</section>
EOF
printf -- '- [Remote Control](https://x/rc.md): drive sessions\n' > "$FX/docs-code.txt"
printf '<a href="/news/announcements">x</a><a href="/news/big-launch">y</a>\n' > "$FX/news.txt"

# 1st run: catch-up = claude-code 2 Added (gateway + Windows + Fixed dropped), sdk-py 1,
# api-notes 1 recent non-fix, apps-changelog 1 (iOS + old dropped); llms + news seed silently.
out=$(run); check "first run catch-up count" "$(count "$out")" 5
rep=$(ls "$T/state/reports/"*.md 2>/dev/null | head -1)
check "report written" "$([ -n "$rep" ] && echo yes)" yes
grep -q 'shiny hook event' "$rep"; check "feature line kept" $? 0
grep -q 'gateway' "$rep"; check "gateway line dropped" $? 1
grep -q 'Fixed a crash' "$rep"; check "fix line dropped" $? 1
grep -q 'Ancient feature' "$rep"; check "old dated entry not in catch-up" $? 1
grep -q 'on_failure' "$rep"; check "keep-a-changelog New Features kept" $? 0
grep -q 'undercount' "$rep"; check "api fix line dropped" $? 1
grep -q 'Projects can now message each other: You can now let one project message & ask another. <https://claude.com/changelog/projects-message>' "$rep"; check "apps changelog entry: title, summary, link" $? 0
grep -q 'lock screen widget' "$rep"; check "apps changelog mobile entry dropped" $? 1
grep -q 'Ancient apps thing' "$rep"; check "apps changelog old entry not in catch-up" $? 1

# 2nd run, nothing changed -> 0 new, no AI, nothing to post
out=$(run); check "second run no new" "$(count "$out")" 0

# New doc page + new version -> exactly those
printf -- '- [Remote Control](https://x/rc.md): drive sessions\n- [Code Mode](https://x/cm.md): js tools\n' > "$FX/docs-code.txt"
sed -i 's/^# Changelog$/# Changelog\n\n## 2.1.3\n\n- Added peer worker pools/' "$FX/claude-code.txt"
printf '<a href="/news/big-launch">y</a><a href="/news/second-launch">z</a>\n' > "$FX/news.txt"
out=$(run); check "delta run count" "$(count "$out")" 3

# Source missing -> reported as failure, not a crash
rm "$FX/news.txt"
out=$(run); echo "$out" | grep -q 'source failures: .*news'; check "missing source reported" $? 0

echo "anthropic-feature-scout: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
