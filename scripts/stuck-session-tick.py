#!/usr/bin/env python3
"""Hourly host tick: find Claude sessions stuck waiting on Lucas, and report what the unattended hook decided.

Lucas 2026-12-05: a session waited five hours on a question while he worked elsewhere. Two parts:
  1. hooks/unattended-defaults.py answers AskUserQuestion with the defaults when nobody is tending a session (no stall).
  2. this tick (cron, hourly): lists sessions whose status has been "waiting" for STUCK_MIN minutes or more. That is a
     dialog the hook could not take: a permission prompt (never auto-approved, by design) or a question opened while
     Lucas was still tending the session. An open dialog cannot be answered from outside, so the tick reports it
     locally: a desktop notification, ~/monitor/alerts.log and /tmp/stuck-session-tick.log. One alert per stall.

Session registry: ~/.claude/sessions/<pid>.json (host and peer container sessions; fields name, status,
statusUpdatedAt, pidDomain, sessionId, cwd). Host-domain sessions are checked for a live pid; container-domain ones
can't be (other pid namespace), so only stalls younger than MAX_AGE_H count.

Usage: stuck-session-tick.py [--dry-run]   env: STUCK_MIN (30), MAX_AGE_H (24), STUCK_TICK_NOTIFY=0 to skip notify-send
"""
from __future__ import annotations

import glob
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HOME = Path.home()
REG = Path(os.environ.get("STUCK_TICK_REGISTRY", str(HOME / ".claude" / "sessions")))
STATE = Path(os.environ.get("PB_UNATTENDED_STATE", str(HOME / ".claude" / "state")))
SEEN = STATE / "stuck-session-tick.seen.json"
ALERTS = HOME / "monitor" / "alerts.log"
STUCK_MIN = float(os.environ.get("STUCK_MIN", "30"))
MAX_AGE_H = float(os.environ.get("MAX_AGE_H", "24"))
def transcript_roots() -> list[Path]:
    """Host transcripts plus each DDEV project's container transcripts (projects sit one or two levels under ~/workspace)."""
    roots = [HOME / ".claude" / "projects"]
    for pat in ("workspace/*/.ddev/claude-code/.claude/projects", "workspace/*/*/.ddev/claude-code/.claude/projects"):
        roots += [Path(p) for p in glob.glob(str(HOME / pat))]
    return roots


def host_domain() -> str:
    """pidDomain of host sessions: the one whose pid is alive in this namespace."""
    for f in REG.glob("*.json"):
        try:
            d = json.loads(f.read_text())
            os.kill(int(d["pid"]), 0)
            return d.get("pidDomain", "")
        except Exception:
            continue
    return ""


def alive(d: dict, hdom: str) -> bool | None:
    if hdom and d.get("pidDomain") == hdom:
        try:
            os.kill(int(d["pid"]), 0)
            return True
        except Exception:
            return False
    return None   # container namespace: unknown


def pending_tool(session_id: str) -> str:
    """Name of the last tool call with no result in the session transcript ('' if none / not found)."""
    for root in transcript_roots():
        for f in root.glob(f"*/{session_id}.jsonl"):
            try:
                with open(f, "rb") as fh:
                    fh.seek(0, 2)
                    fh.seek(max(0, fh.tell() - 2_000_000))
                    lines = fh.read().decode("utf-8", "replace").splitlines()
            except OSError:
                continue
            uses, results = {}, set()
            for line in lines:
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                for c in (e.get("message") or {}).get("content") or []:
                    if isinstance(c, dict) and c.get("type") == "tool_use":
                        uses[c.get("id")] = c.get("name", "")
                    elif isinstance(c, dict) and c.get("type") == "tool_result":
                        results.add(c.get("tool_use_id"))
            open_ = [n for i, n in uses.items() if i not in results]
            return open_[-1] if open_ else ""
    return ""


def unattended_summary(since: float) -> str:
    f = STATE / "unattended-defaults.log"
    if not f.exists():
        return ""
    answered = skipped = 0
    for line in f.read_text(errors="replace").splitlines()[-2000:]:
        try:
            r = json.loads(line)
            if datetime.fromisoformat(r["at"]).timestamp() < since:
                continue
        except Exception:
            continue
        answered += r.get("decision") == "answered"
        skipped += r.get("decision") == "skip-sensitive"
    return f"unattended defaults in the last hour: {answered} answered, {skipped} sensitive skipped" if answered or skipped else ""


def main() -> int:
    dry = "--dry-run" in sys.argv
    now = time.time()
    hdom = host_domain()
    try:
        seen = json.loads(SEEN.read_text())
    except Exception:
        seen = {}
    stuck = []
    for f in sorted(REG.glob("*.json")):
        try:
            d = json.loads(f.read_text())
        except Exception:
            continue
        if d.get("status") != "waiting":
            continue
        since_min = (now * 1000 - (d.get("statusUpdatedAt") or 0)) / 60000
        if since_min < STUCK_MIN or since_min > MAX_AGE_H * 60:
            continue
        if alive(d, hdom) is False:
            continue
        key = f"{d.get('sessionId')}:{d.get('statusUpdatedAt')}"
        tool = pending_tool(d.get("sessionId", ""))
        what = ("a question opened while you were tending it" if tool == "AskUserQuestion"
                else f"a permission prompt ({tool})" if tool else "your input")
        stuck.append({"key": key, "name": d.get("name") or d.get("sessionId", "")[:8], "min": int(since_min),
                      "what": what, "cwd": d.get("cwd"), "new": key not in seen})
    summary = unattended_summary(now - 3600)
    stamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
    for s in stuck:
        print(f"{stamp} STUCK {s['name']} waiting {s['min']} min on {s['what']} ({s['cwd']}){'' if s['new'] else ' [already alerted]'}")
    if summary:
        print(f"{stamp} {summary}")
    if not stuck and not summary:
        print(f"{stamp} ok: no session stuck waiting")
    new = [s for s in stuck if s["new"]]
    if dry:
        return 0
    if new:
        msg = "; ".join(f"{s['name']} waiting {s['min']} min on {s['what']}" for s in new)
        try:
            ALERTS.parent.mkdir(parents=True, exist_ok=True)
            with open(ALERTS, "a") as fh:
                fh.write(f"{stamp} stuck-session-tick: {msg}\n")
        except OSError:
            pass
        if os.environ.get("STUCK_TICK_NOTIFY", "1") != "0":
            subprocess.run(["notify-send", "-u", "critical", "Claude session waiting on you", msg],
                           env={**os.environ, "DISPLAY": os.environ.get("DISPLAY", ":0"),
                                "DBUS_SESSION_BUS_ADDRESS": os.environ.get("DBUS_SESSION_BUS_ADDRESS",
                                                                           f"unix:path=/run/user/{os.getuid()}/bus")},
                           capture_output=True, timeout=10)
    STATE.mkdir(parents=True, exist_ok=True)
    keep = {s["key"]: now for s in stuck}
    keep.update({k: v for k, v in seen.items() if now - v < MAX_AGE_H * 3600})
    SEEN.write_text(json.dumps(keep))
    return 0


if __name__ == "__main__":
    sys.exit(main())
