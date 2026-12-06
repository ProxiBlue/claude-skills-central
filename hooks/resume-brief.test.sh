#!/usr/bin/env bash
# Tests for resume-brief.sh: briefs once per boot, from the newest snapshot BEFORE the boot, silent otherwise.
set -u
HOOK="$(cd "$(dirname "$0")" && pwd)/resume-brief.sh"
PASS=0; FAIL=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/snapshots"
echo -e "# old\n## Sessions\n- **before-boot-old**" > "$T/snapshots/a.md"; touch -d '@1000' "$T/snapshots/a.md"
echo -e "# newest before boot\n## Sessions\n- **before-boot**" > "$T/snapshots/b.md"; touch -d '@2000' "$T/snapshots/b.md"
echo -e "# after boot\n## Sessions\n- **after-boot**" > "$T/snapshots/c.md"; touch -d '@4000' "$T/snapshots/c.md"
out=$(RESUME_DIR="$T" RESUME_BTIME=3000 bash "$HOOK")
ok "briefs from newest snapshot before boot" '[[ "$out" == *before-boot\** ]] || [[ "$out" == *"**before-boot**"* ]]'
ok "does not use a snapshot written after boot" '[[ "$out" != *after-boot* ]]'
ok "does not use an older snapshot" '[[ "$out" != *before-boot-old* ]]'
ok "tells the session not to resume things itself" '[[ "$out" == *"Do not resume or restart anything yourself"* ]]'
out2=$(RESUME_DIR="$T" RESUME_BTIME=3000 bash "$HOOK")
ok "silent the second time in the same boot" '[ -z "$out2" ]'
out3=$(RESUME_DIR="$T" RESUME_BTIME=500 bash "$HOOK")
ok "silent when no snapshot predates the boot" '[ -z "$out3" ]'
out4=$(RESUME_DIR="$T/missing" RESUME_BTIME=3000 bash "$HOOK"; echo "rc=$?")
ok "no snapshot dir: exit 0, no brief" '[ "$out4" = "rc=0" ]'
echo "resume-brief tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
