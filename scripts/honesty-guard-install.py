#!/usr/bin/env python3
"""Install (or remove) the fleet "honesty guard": a Stop hook of type `agent` that checks every final answer
for claims no tool result backs, and sends Claude back to look (host-tickets #19, owner 2026-12-11:
"Don't assume, don't think. Go look. Always. ... create a way (not you promising) to not happen again").

Run by the OWNER (it edits Claude Code settings, which agents may not do on a peer's say-so):
    python3 ~/claude-skills-central/scripts/honesty-guard-install.py                  # model sonnet (default)
    python3 ~/claude-skills-central/scripts/honesty-guard-install.py --model opus     # strictest, costliest
    python3 ~/claude-skills-central/scripts/honesty-guard-install.py --model haiku    # cheapest, weakest
    python3 ~/claude-skills-central/scripts/honesty-guard-install.py --remove
    python3 ~/claude-skills-central/scripts/honesty-guard-install.py --dry-run

Files: the host's live ~/.claude/settings.json, its source host/settings.json, and every container settings file
(root settings.json, profiles/{python,node,magento,drupal}/settings.json). They are single-file bind mounts in
the containers, so each is rewritten IN PLACE (same inode), never replaced. Idempotent: an existing guard
entry is updated, never duplicated. The prompt lives in hooks/honesty-guard-prompt.txt.
Block log: scripts/honesty-guard-report.py.
"""
import argparse
import json
import os
from pathlib import Path

CSC = Path(__file__).resolve().parent.parent
MARK = "HONESTY GUARD"
FILES = [Path.home() / ".claude/settings.json", CSC / "host/settings.json", CSC / "settings.json",
         *(CSC / f"profiles/{p}/settings.json" for p in ("python", "node", "magento", "drupal"))]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="sonnet", choices=["sonnet", "opus", "haiku"])
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    prompt = (CSC / "hooks/honesty-guard-prompt.txt").read_text().strip()
    assert "HONESTY GUARD: unsupported claims" in prompt
    entry = {"hooks": [{"type": "agent", "prompt": prompt, "model": a.model, "timeout": a.timeout}]}
    for f in FILES:
        if not f.exists():
            print(f"skip (missing): {f}")
            continue
        ino = os.stat(f).st_ino
        with open(f, "r+", encoding="utf-8") as fh:
            d = json.load(fh)
            hooks = d.setdefault("hooks", {})
            stops = [s for s in hooks.get("Stop", []) if MARK not in json.dumps(s)]
            had = len(hooks.get("Stop", [])) != len(stops)
            if not a.remove:
                stops.append(entry)
            if stops:
                hooks["Stop"] = stops
            else:
                hooks.pop("Stop", None)
            action = ("removed" if had else "not present") if a.remove else ("updated" if had else "installed")
            if not a.dry_run:
                fh.seek(0)
                fh.write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")
                fh.truncate()
        if not a.dry_run:
            json.loads(f.read_text())
            assert os.stat(f).st_ino == ino, f"{f}: inode changed"
        print(f"{action}{' (dry run)' if a.dry_run else ''}: {f}" + ("" if a.remove else f" [model {a.model}]"))
    if not a.remove and not a.dry_run:
        print("Running sessions pick it up at their next turn end. pdftovec: remove html-b4's local copy from "
              "/var/www/html/.claude/settings.local.json so the check doesn't run twice.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
