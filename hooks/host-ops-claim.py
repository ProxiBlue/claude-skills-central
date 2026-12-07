#!/usr/bin/env python3
"""UserPromptSubmit hook (host only): keep one live host session named "host-ops".

Lucas 2026-11-27: "we need a way to always ensure one host session is host-ops."

Two layers:
  1. Launch: scripts/claude-session-name gives "host-ops" to a new host session when no live
     session holds it.
  2. This hook: when the host-ops session has exited and no new one was launched, the next host
     session to submit a prompt claims the name through the hook output's sessionTitle. Claude
     Code writes that into the session registry (nameSource "hook"), so SendMessage reaches it
     as host-ops. Verified 2026-11-27 on v2.1.321: a SessionStart sessionTitle and a blocked
     prompt's sessionTitle do NOT rename the registry entry; only a prompt that goes through does.

Never claims for:
  - a container session (containers address the host, they are never host-ops)
  - a session on the second account: CLAUDE_SESSION_NAME_PREFIX other than "host" (scripts/claude-pro
    sets "pro"; Lucas 2026-12-07). host-ops is always-on, so it stays on the main account's limits.
  - a session whose cwd is ~ (host-home, outside the lock zone)
  - a session Lucas named himself (registry nameSource "user" without the namer's "host-" prefix)
  - a session while another one claimed within the last CLAIM_WINDOW seconds (two prompts racing)

Test hooks: everything claude-session-name reads (CLAUDE_SESSION_NAME_REGISTRY,
CLAUDE_SESSION_NAME_ALIVE, CLAUDE_SESSION_NAME_HOME, CLAUDE_SESSION_NAME_CONTAINER), plus
HOST_OPS_CLAIM_LOCK (claim file path) and HOST_OPS_CLAIM_NOW (epoch seconds).
"""
import glob
import json
import os
import sys
import time
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path

CLAIM_WINDOW = 120

_loader = SourceFileLoader(
    "claude_session_name",
    str(Path(__file__).resolve().parent.parent / "scripts" / "claude-session-name"),
)
namer = module_from_spec(spec_from_loader(_loader.name, _loader))
_loader.exec_module(namer)


def registry_dir():
    return os.environ.get("CLAUDE_SESSION_NAME_REGISTRY") or os.path.join(
        os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "sessions")


def own_entry(session_id):
    for path in glob.glob(os.path.join(registry_dir(), "*.json")):
        try:
            rec = json.load(open(path))
        except (OSError, ValueError):
            continue
        if rec.get("sessionId") == session_id:
            return rec
    return None


def in_container():
    return os.environ.get(
        "CLAUDE_SESSION_NAME_CONTAINER", "1" if os.path.exists("/.dockerenv") else "0") == "1"


def lock_path():
    return os.environ.get("HOST_OPS_CLAIM_LOCK") or os.path.join(registry_dir(), "..", "host-ops-claim.json")


def recently_claimed_by_other(session_id, now):
    try:
        claim = json.load(open(lock_path()))
    except (OSError, ValueError):
        return False
    return claim.get("sessionId") != session_id and now - float(claim.get("at", 0)) < CLAIM_WINDOW


def should_claim(payload, now):
    if in_container():
        return False
    if (os.environ.get("CLAUDE_SESSION_NAME_PREFIX") or "host") != "host":
        return False
    session_id = payload.get("session_id")
    if not session_id or namer.HOST_OPS in namer.live_names():
        return False
    own = own_entry(session_id)
    if not own:
        return False
    home = os.environ.get("CLAUDE_SESSION_NAME_HOME") or os.path.expanduser("~")
    cwd = own.get("cwd") or payload.get("cwd") or ""
    if os.path.realpath(cwd) == os.path.realpath(home):
        return False
    name = own.get("name") or ""
    if own.get("nameSource") == "user" and not name.startswith("host-"):
        return False
    return not recently_claimed_by_other(session_id, now)


def main():
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    now = float(os.environ.get("HOST_OPS_CLAIM_NOW") or time.time())
    if not should_claim(payload, now):
        return 0
    try:
        with open(lock_path(), "w") as f:
            json.dump({"sessionId": payload["session_id"], "at": now}, f)
    except OSError:
        pass
    print(json.dumps({
        "systemMessage": "host-ops: no live host-ops session, so this one took the name.",
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "sessionTitle": namer.HOST_OPS,
            "additionalContext": "This session is now named host-ops (no other live host-ops). "
                                 "Container sessions send [host-task] / [peer-ask] / [test-slot] "
                                 "messages to host-ops, so they land here.",
        },
    }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
