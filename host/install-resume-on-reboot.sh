#!/usr/bin/env bash
# Install resume-on-reboot (Lucas 2026-12-06). Run it yourself: it changes your crontab and the live host settings.
#   1. cron: scripts/resume-snapshot.py every 15 min (through cron-guard, so failures reach the alerts panel)
#   2. host settings: SessionStart (startup) -> hooks/resume-brief.sh, written IN PLACE (keeps the inode; the file is
#      symlinked as ~/.claude/settings.json)
#   3. commands: ~/.local/bin/safe-shutdown and safe-reboot (already linked; re-linked here to be sure)
set -eu
CSC="$HOME/claude-skills-central"
LINE="*/15 * * * * PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin $CSC/scripts/cron-guard.sh resume-snapshot /usr/bin/python3 $CSC/scripts/resume-snapshot.py >> /tmp/resume-snapshot.log 2>&1"
if crontab -l 2>/dev/null | grep -q 'resume-snapshot.py'; then echo "cron: already there"; else (crontab -l 2>/dev/null; echo "$LINE") | crontab - && echo "cron: added"; fi
python3 - "$CSC/host/settings.json" <<'PY'
import json, sys
path = sys.argv[1]
s = json.load(open(path))
ss = s.setdefault('hooks', {}).setdefault('SessionStart', [])
cmd = 'bash /home/lucas/claude-skills-central/hooks/resume-brief.sh'
if any(h.get('command') == cmd for e in ss for h in e.get('hooks', [])):
    print('settings: hook already wired')
else:
    ss.append({'matcher': 'startup', 'hooks': [{'type': 'command', 'command': cmd, 'timeout': 10}]})
    with open(path, 'r+') as f:          # in place: same inode
        f.seek(0); f.write(json.dumps(s, indent=2) + '\n'); f.truncate()
    print('settings: SessionStart(startup) -> resume-brief.sh wired')
PY
ln -sf "$CSC/scripts/safe-shutdown.sh" "$HOME/.local/bin/safe-shutdown"
ln -sf "$CSC/scripts/safe-shutdown.sh" "$HOME/.local/bin/safe-reboot"
echo "commands: safe-shutdown, safe-reboot"
