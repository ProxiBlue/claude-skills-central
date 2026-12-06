#!/usr/bin/env bash
# SessionStart (host, matcher "startup"): after a boot, tell the FIRST host session what everything was doing before it.
# Lucas 2026-12-06: "on a shutdown or reboot we write out a resume file, and on start we read it back".
# Source: the newest ~/.claude/resume/snapshots/*.md written BEFORE this boot (scripts/resume-snapshot.py runs every
# 15 min and from safe-shutdown, so a power cut loses at most 15 min). Prints once per boot (marker file), then stays
# quiet. Never blocks: any failure exits 0 with no output.
set -u
DIR="${RESUME_DIR:-$HOME/.claude/resume}"
BTIME="${RESUME_BTIME:-$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null)}"
[ -n "$BTIME" ] && [ -d "$DIR/snapshots" ] || exit 0
MARK="$DIR/briefed-$BTIME"
[ -e "$MARK" ] && exit 0
SNAP=""
for f in $(ls -1t "$DIR"/snapshots/*.md 2>/dev/null); do
  if [ "$(stat -c %Y "$f")" -lt "$BTIME" ]; then SNAP="$f"; break; fi
done
[ -n "$SNAP" ] || exit 0
touch "$MARK" 2>/dev/null
find "$DIR" -maxdepth 1 -name 'briefed-*' -mtime +30 -delete 2>/dev/null
echo "RESUME AFTER REBOOT: this machine booted at $(date -d "@$BTIME" '+%Y-%m-%d %H:%M'). The last snapshot before it ($(date -r "$SNAP" '+%H:%M')) says what was going on. Tell Lucas in a few lines what was in flight, which sessions he may want back (the resume commands are below), and any RESUME.md to read. Do not resume or restart anything yourself."
echo
sed -n '/^## Sessions/,$p' "$SNAP" | head -60
exit 0
