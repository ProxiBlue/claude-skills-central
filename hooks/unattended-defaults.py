#!/usr/bin/env python3
"""PreToolUse hook (matcher: AskUserQuestion). Unattended sessions take the defaults instead of waiting.

Lucas 2026-12-05: a session sat for five hours on a question while he worked in another session. When nobody is
tending a session, its questions are answered with the defaults and the work continues.

"Not tended" (any one):
  - Lucas has not typed a prompt into THIS session for PB_UNATTENDED_TENDED_MIN minutes (default 10), read from the
    session transcript (cross-session messages, task notifications and system text do not count as typing);
  - the desktop has been idle for PB_UNATTENDED_AWAY_MIN minutes (default 15, xprintidle; skipped where unavailable).

Then each question gets the option whose label contains "(Recommended)", else the first option (multi-select: every
recommended option, else the first). The tool runs without a dialog, and Claude is told which answers were picked so it
says so in its next message. Every decision goes to ~/.claude/state/unattended-defaults.log (JSON lines).

Never auto-answered: questions or options about deleting, pushing live, money, or credentials. The session is told to
skip that step, carry on, and list the question for Lucas instead (the tool is denied, so it does not block either).
Permission prompts are a different mechanism and are never touched by this hook.

Overrides: PB_UNATTENDED=off (always ask), PB_UNATTENDED=on (always answer); or the file ~/.claude/state/unattended-off.
Fails open: any error -> exit 0 with no output, the normal dialog shows.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

STATE = Path(os.environ.get("PB_UNATTENDED_STATE", str(Path.home() / ".claude" / "state")))
TENDED_MIN = float(os.environ.get("PB_UNATTENDED_TENDED_MIN", "10"))
AWAY_MIN = float(os.environ.get("PB_UNATTENDED_AWAY_MIN", "15"))
SENSITIVE = re.compile(
    r"\b(delet\w*|drop (?:table|database|the|it|them|all)|dropping|destroy\w*|wipe\w*|purg\w*|truncat\w*|rm -rf|reset --hard|force[- ]push|"
    r"push(?:ing|ed)? (?:to )?(?:live|prod\w*|main|master)|deploy\w* to (?:live|prod\w*)|merge\w* (?:in)?to (?:live|prod\w*)|"
    r"purchas\w*|buy\w*|pay|pays|paying|paid|payments?|paypal|refund\w*|invoice\w*|charg(?:e|es|ed|ing)|credit card|bank\w*|"
    r"password\w*|credential\w*|api[ _-]?key\w*|secret\w*|token\w*|2fa|otp)\b", re.I)
NOT_TYPING = ("<cross-session-message", "<task-notification", "<system-reminder", "[SYSTEM NOTIFICATION",
              "<local-command", "<command-name>", "Caveat:", "[Request interrupted")


def log(rec: dict) -> None:
    try:
        STATE.mkdir(parents=True, exist_ok=True)
        rec["at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
        with open(STATE / "unattended-defaults.log", "a") as fh:
            fh.write(json.dumps(rec) + "\n")
    except OSError:
        pass


def _ts(s: str | None) -> float | None:
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def last_typed(transcript: str | None) -> float | None:
    """Epoch seconds of the last prompt Lucas typed into this session, or None if none found."""
    if not transcript or not os.path.isfile(transcript):
        return None
    try:
        with open(transcript, "rb") as fh:
            fh.seek(0, 2)
            size = fh.tell()
            fh.seek(max(0, size - 4_000_000))
            lines = fh.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    for line in reversed(lines):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") != "user" or e.get("isMeta") or e.get("isSidechain"):
            continue
        content = (e.get("message") or {}).get("content")
        texts = [content] if isinstance(content, str) else [
            c.get("text", "") for c in content or [] if isinstance(c, dict) and c.get("type") == "text"]
        if not texts:
            continue                                    # tool results are not typing
        text = "\n".join(t for t in texts if t).lstrip()
        if not text or text.startswith(NOT_TYPING):
            continue
        return _ts(e.get("timestamp"))
    return None


def desktop_idle_min() -> float | None:
    try:
        out = subprocess.run(["xprintidle"], capture_output=True, text=True, timeout=2,
                             env={**os.environ, "DISPLAY": os.environ.get("DISPLAY", ":0")})
        return int(out.stdout.strip()) / 60000 if out.returncode == 0 else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def pick(q: dict) -> str:
    opts = [o.get("label", "") for o in q.get("options") or [] if o.get("label")]
    rec = [o for o in opts if "recommended" in o.lower()]
    if q.get("multiSelect"):
        return ", ".join(rec) if rec else (opts[0] if opts else "")
    return rec[0] if rec else (opts[0] if opts else "")


def decide(data: dict, now: float | None = None) -> dict | None:
    """The hook output (dict) or None to let the normal dialog show."""
    now = now or time.time()
    mode = os.environ.get("PB_UNATTENDED", "").lower()
    if mode == "off" or (STATE / "unattended-off").exists():
        return None
    inp = data.get("tool_input") or {}
    questions = inp.get("questions") or []
    if not questions:
        return None
    why = None
    if mode == "on":
        why = "PB_UNATTENDED=on"
    else:
        typed = last_typed(data.get("transcript_path"))
        if typed is not None and (now - typed) / 60 >= TENDED_MIN:
            why = f"Lucas has not typed in this session for {int((now - typed) / 60)} min"
        idle = desktop_idle_min()
        if why is None and idle is not None and idle >= AWAY_MIN:
            why = f"the desktop has been idle for {int(idle)} min"
    if why is None:
        return None
    blob = json.dumps(questions)
    sid = data.get("session_id", "")
    if SENSITIVE.search(blob):
        log({"session": sid, "cwd": data.get("cwd"), "decision": "skip-sensitive", "why": why,
             "questions": [q.get("question") for q in questions]})
        return {"hookSpecificOutput": {
            "hookEventName": "PreToolUse", "permissionDecision": "deny",
            "permissionDecisionReason": (
                f"Unattended ({why}). This question involves deleting, going live, money or credentials, so it was not "
                "answered automatically. Do not wait: skip that step, carry on with the rest of the work, and list this "
                "question for Lucas in your next message.")}}
    answers = {q.get("question", ""): pick(q) for q in questions}
    log({"session": sid, "cwd": data.get("cwd"), "decision": "answered", "why": why, "answers": answers})
    picked = "; ".join(f"{k!r} -> {v!r}" for k, v in answers.items())
    return {"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "allow",
        "permissionDecisionReason": f"Unattended: defaults picked ({why}).",
        "updatedInput": {**inp, "answers": answers},
        "additionalContext": (
            f"Unattended ({why}): the question was answered with the defaults (recommended option, else the first): "
            f"{picked}. Carry on with these. Say in your next message which defaults were used so Lucas can change them.")}}


def main() -> int:
    try:
        data = json.load(sys.stdin)
        if data.get("tool_name") != "AskUserQuestion":
            return 0
        out = decide(data)
        if out:
            print(json.dumps(out))
    except Exception:   # fail open: the normal dialog shows
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
