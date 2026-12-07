#!/usr/bin/env python3
"""Write a "where was everything" snapshot, so a reboot or a power cut loses no context.

Lucas 2026-12-06: "on a shutdown or reboot we write out a resume file, and on start we read it back".
Run by cron every 15 minutes (power cuts skip any shutdown step) and by safe-shutdown / safe-reboot.
After boot, hooks/resume-brief.sh shows the newest snapshot to the first host session.

Writes ~/.claude/resume/snapshots/<YYYY-MM-DD-HHMM>.md and ~/.claude/resume/latest.md; keeps the last 96 (one day).
Read-only otherwise: it never commits, stashes or stops anything.
usage: resume-snapshot.py [--reason TEXT] [--print]
"""
import argparse, glob, json, os, re, subprocess, time
from pathlib import Path

HOME = Path.home()
OUT = HOME / '.claude' / 'resume'
KEEP = 96
RECENT_S = 48 * 3600          # sessions active in the last 48 h
WORKSPACE = HOME / 'workspace'


def sh(*cmd, timeout=20, cwd=None):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, cwd=cwd)
        return r.stdout.strip()
    except Exception:
        return ''


def ddev_projects():
    try:
        raw = json.loads(sh('ddev', 'list', '-j', timeout=60) or '{}')
        items = raw.get('raw', raw) if isinstance(raw, dict) else raw
        return {p['name']: {'root': p.get('approot', ''), 'status': p.get('status', '')} for p in items if isinstance(p, dict) and p.get('name')}
    except Exception:
        return {}


def last_prompt(transcript: Path) -> str:
    """Last thing the user typed in a session (skips tool results and hook noise)."""
    try:
        with transcript.open('rb') as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - 400_000))
            lines = f.read().decode('utf-8', 'ignore').splitlines()
    except OSError:
        return ''
    for line in reversed(lines):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if d.get('type') != 'user' or d.get('isMeta') or d.get('isCompactSummary'):
            continue
        c = (d.get('message') or {}).get('content')
        text = c if isinstance(c, str) else ' '.join(x.get('text', '') for x in c if isinstance(x, dict) and x.get('type') == 'text') if isinstance(c, list) else ''
        text = re.sub(r'<[^>]+>[\s\S]*?</[^>]+>', ' ', text).strip()
        # skip injected material: system reminders, tool output, pasted instruction blocks, slash-command echoes
        if not text or text.startswith(('[SYSTEM', '#', 'Caveat:', 'This session is being continued')) or len(text) > 2000:
            continue
        return ' '.join(text.split())[:220]
    return ''


def sessions(projects):
    out = []
    for f in glob.glob(str(HOME / '.claude' / 'sessions' / '*.json')):
        try:
            d = json.load(open(f))
        except (OSError, ValueError):
            continue
        upd = (d.get('updatedAt') or 0) / 1000
        if time.time() - upd > RECENT_S:
            continue
        name, sid, cwd = d.get('name') or '?', d.get('sessionId', ''), d.get('cwd', '')
        if cwd.startswith('/var/www/html'):
            proj = re.sub(r'-\d+$', '', name)
            root = projects.get(proj, {}).get('root') or ''
            tdir = Path(root) / '.ddev' / 'claude-code' / '.claude' / 'projects' / '-var-www-html' if root else None
            where, resume = f'container {proj}', (f'cd {root} && ddev claude --resume {sid}' if root else f'(project {proj} not found)')
        else:
            root = cwd
            tdir = HOME / '.claude' / 'projects' / cwd.replace('/', '-')
            # pro-* = second account (scripts/claude-pro); resuming it with plain claude would switch account.
            pro = name.startswith('pro-')
            where = 'host (pro account)' if pro else 'host'
            resume = f"cd {cwd} && {'claude-pro' if pro else 'claude'} --resume {sid}"
        t = tdir / f'{sid}.jsonl' if tdir else None
        out.append({'name': name, 'where': where, 'root': root, 'status': d.get('status', ''), 'updated': upd,
                    'prompt': last_prompt(t) if t and t.exists() else '', 'resume': resume})
    seen, uniq = set(), []
    for s_ in sorted(out, key=lambda s: -s['updated']):   # stale registry entries can repeat a session id
        if s_['resume'] in seen:
            continue
        seen.add(s_['resume'])
        uniq.append(s_)
    return uniq


def repo_state(root):
    if not root or not (Path(root) / '.git').exists():
        return None
    branch = sh('git', '-C', root, 'branch', '--show-current')
    dirty = len([l for l in sh('git', '-C', root, 'status', '--porcelain').splitlines() if l.strip()])
    ahead = sh('git', '-C', root, 'rev-list', '--count', '@{u}..HEAD') if sh('git', '-C', root, 'rev-parse', '--abbrev-ref', '@{u}') else ''
    notes = [p for p in ('RESUME.md', 'TODO.md') if (Path(root) / p).exists()]
    return {'branch': branch, 'dirty': dirty, 'ahead': ahead, 'notes': notes}


def in_flight():
    rows = []
    t = sh('bash', '-lc', 'command -v tests-running >/dev/null && tests-running 2>&1')
    if t and 'No test runs' not in t:
        runs = [l for l in t.splitlines()[1:] if l.strip()]
        rows.append('Tests running: ' + '; '.join(' '.join(l.split()[:6]) for l in runs[:5]))
    for name, port in (('motion-local', 8812), ('voice-local', 8811)):
        h = sh('curl', '-s', '-m', '3', f'http://127.0.0.1:{port}/health')
        try:
            d = json.loads(h)
            if d.get('busy') or d.get('queued'):
                rows.append(f"{name}: busy (queued {d.get('queued', 0)}) — a render/voice job was running")
        except ValueError:
            pass
    g = sh('bash', '-lc', "docker logs --since 5m graphiti-mcp 2>&1 | grep -c 'Processing episode'")
    if g and g.isdigit() and int(g) > 0:
        rows.append(f'Graphiti: {g} episodes processed in the last 5 min — its queue is in memory and a shutdown drops what is left')
    return rows


def recent_notes():
    """RESUME.md / TODO.md files changed in the last 7 days under ~/workspace (depth 4)."""
    found = []
    for p in WORKSPACE.glob('*/*/RESUME.md'):
        if time.time() - p.stat().st_mtime < 7 * 86400:
            found.append(p)
    for p in WORKSPACE.glob('*/RESUME.md'):
        if time.time() - p.stat().st_mtime < 7 * 86400:
            found.append(p)
    return sorted(found, key=lambda p: -p.stat().st_mtime)


def build(reason):
    now = time.strftime('%Y-%m-%d %H:%M')
    projects = ddev_projects()
    ss = sessions(projects)
    lines = [f'# Resume snapshot {now}', '', f'Reason: {reason}. Written by claude-skills-central/scripts/resume-snapshot.py.', '']
    lines += ['## Sessions (active in the last 48 h)', '']
    if not ss:
        lines.append('none')
    for s in ss:
        ago = int((time.time() - s['updated']) // 60)
        lines.append(f"- **{s['name']}** ({s['where']}, {s['status']}, {ago} min ago)")
        if s['prompt']:
            lines.append(f"  - last asked: \"{s['prompt']}\"")
        lines.append(f"  - resume: `{s['resume']}`")
    roots = {}
    for s in ss:
        if s['root']:
            roots.setdefault(s['root'], s['name'])
    lines += ['', '## Repos those sessions work in', '']
    for root, name in roots.items():
        st = repo_state(root)
        if st:
            extra = f", {st['ahead']} unpushed" if st['ahead'] and st['ahead'] != '0' else ''
            note = f", notes: {', '.join(st['notes'])}" if st['notes'] else ''
            lines.append(f"- {root}: branch {st['branch']}, {st['dirty']} uncommitted files{extra}{note}")
    rn = recent_notes()
    if rn:
        lines += ['', '## RESUME.md files changed this week', ''] + [f'- {p}' for p in rn]
    fl = in_flight()
    lines += ['', '## In flight when this was written', ''] + ([f'- {r}' for r in fl] or ['- nothing busy'])
    return '\n'.join(lines) + '\n'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--reason', default='scheduled (every 15 min)')
    ap.add_argument('--print', action='store_true')
    a = ap.parse_args()
    text = build(a.reason)
    snaps = OUT / 'snapshots'
    snaps.mkdir(parents=True, exist_ok=True)
    f = snaps / f"{time.strftime('%Y-%m-%d-%H%M')}.md"
    f.write_text(text)
    (OUT / 'latest.md').write_text(text)
    for old in sorted(snaps.glob('*.md'))[:-KEEP]:
        old.unlink()
    if a.print:
        print(text)
    else:
        print(f'wrote {f}')


if __name__ == '__main__':
    main()
