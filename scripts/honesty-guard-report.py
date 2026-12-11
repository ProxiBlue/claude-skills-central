#!/usr/bin/env python3
"""How often did the honesty guard block an answer? (host-tickets #19: "how often is that happening")

Scans the session transcripts on this machine (the host's ~/.claude/projects and every DDEV project's
.ddev/claude-code/.claude/projects) for the guard's block message ("HONESTY GUARD: unsupported claims"),
counting it only where Claude Code fed it back to the session (not where an agent typed the prompt text).

    python3 ~/claude-skills-central/scripts/honesty-guard-report.py            # last 7 days, per project and day
    python3 ~/claude-skills-central/scripts/honesty-guard-report.py --days 30 --examples 3
"""
import argparse
import collections
import datetime as dt
import json
import time
from pathlib import Path

MARK = "HONESTY GUARD: unsupported claims"
ROOTS = [Path.home() / ".claude/projects", *Path.home().glob("workspace/*/.ddev/claude-code/.claude/projects"),
         *Path.home().glob("workspace/*/*/.ddev/claude-code/.claude/projects")]


def feedback_text(entry: dict) -> str | None:
    """The block text when this transcript line is hook feedback to the session, else None."""
    if entry.get("type") == "assistant":
        return None  # Claude's own output (including tool_use inputs that merely contain the prompt)
    msg = entry.get("message") or {}
    content = msg.get("content") if isinstance(msg, dict) else None
    texts = []
    if isinstance(content, str):
        texts.append(content)
    elif isinstance(content, list):
        texts += [c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text"]
    for k in ("content", "stopReason", "reason", "hookOutput"):
        if isinstance(entry.get(k), str):
            texts.append(entry[k])
    hit = next((t for t in texts if MARK in t), None)
    return hit


def project_of(path: Path, root: Path) -> str:
    if root == Path.home() / ".claude/projects":
        return "host:" + path.parent.name.replace("-home-lucas-", "").replace("-", "/")[:40]
    return root.parent.parent.parent.parent.name  # <project>/.ddev/claude-code/.claude/projects


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=7)
    ap.add_argument("--examples", type=int, default=0)
    a = ap.parse_args()
    since = time.time() - a.days * 86400
    by = collections.Counter()
    sessions = collections.defaultdict(set)
    examples = []
    for root in ROOTS:
        if not root.is_dir():
            continue
        for f in root.rglob("*.jsonl"):
            if f.stat().st_mtime < since:
                continue
            with open(f, errors="replace") as fh:
                for line in fh:
                    if MARK not in line:
                        continue
                    try:
                        e = json.loads(line)
                    except ValueError:
                        continue
                    text = feedback_text(e)
                    if not text:
                        continue
                    day = (e.get("timestamp") or "")[:10] or dt.date.fromtimestamp(f.stat().st_mtime).isoformat()
                    proj = project_of(f, root)
                    by[(proj, day)] += 1
                    sessions[proj].add(f.stem)
                    if len(examples) < a.examples:
                        examples.append((proj, day, text[:300]))
    if not by:
        print(f"No honesty-guard blocks in the last {a.days} days.")
        return 0
    print(f"Honesty-guard blocks, last {a.days} days")
    per_proj = collections.Counter()
    for (proj, day), n in sorted(by.items()):
        per_proj[proj] += n
        print(f"  {day}  {proj:30s} {n}")
    print("Per project: " + ", ".join(f"{p} {n} ({len(sessions[p])} sessions)" for p, n in per_proj.most_common()))
    for proj, day, text in examples:
        print(f"\n[{day} {proj}] {text}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
