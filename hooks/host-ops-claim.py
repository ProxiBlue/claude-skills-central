#!/usr/bin/env python3
"""UserPromptSubmit hook (host only): keep one live session in each always-on role.

Roles (scripts/claude-session-name ROLES, by CLAUDE_SESSION_NAME_PREFIX):
  host-ops    main-account host sessions (prefix "host"). Lucas 2026-11-27: "we need a way to
              always ensure one host session is host-ops."
  pro-claude  Pro-account sessions (prefix "pro", set by scripts/claude-pro). Lucas 2026-12-08:
              the research desk other sessions offload text-heavy search to
              (rules/reference/pro-offload.md).

Two layers:
  1. Launch: scripts/claude-session-name gives the role name to a new session when no live
     session holds it.
  2. This hook: when the holder has exited and no new one was launched, the next session with
     that prefix to submit a prompt claims the name through the hook output's sessionTitle.
     Claude Code writes that into the session registry (nameSource "hook"), so SendMessage
     reaches it by the role name. Verified 2026-11-27 on v2.1.321: a SessionStart sessionTitle and a blocked
     prompt's sessionTitle do NOT rename the registry entry; only a prompt that goes through does.

Never claims for:
  - a container session (containers address the host, they are never host-ops)
  - a prefix with no role. A Pro session only ever claims pro-claude and a main-account session
    only host-ops: host-ops is always-on, so it stays on the main account's limits.
  - a session whose cwd is ~ (host-home, outside the lock zone)
  - a session Lucas named himself (registry nameSource "user" without the namer's "<prefix>-")
  - a session while another one claimed within the last CLAIM_WINDOW seconds (two prompts racing)

Test hooks: everything claude-session-name reads (CLAUDE_SESSION_NAME_REGISTRY,
CLAUDE_SESSION_NAME_ALIVE, CLAUDE_SESSION_NAME_HOME, CLAUDE_SESSION_NAME_CONTAINER), plus
CLAUDE_SESSION_NAME_PREFIX, HOST_OPS_CLAIM_LOCK (claim file path) and HOST_OPS_CLAIM_NOW (epoch
seconds).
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


# What the claiming session (systemMessage, for Lucas) and its Claude (additionalContext) are told.
TOLD = {
    namer.HOST_OPS: (
        "host-ops: no live host-ops session, so this one took the name.",
        "This session is now named host-ops (no other live host-ops). Container sessions send "
        "[host-task] / [peer-ask] / [test-slot] messages to host-ops, so they land here."),
    namer.PRO_DESK: (
        "pro-claude: no live pro-claude session, so this one took the name.",
        "This session is now named pro-claude (no other live pro-claude): the fleet's research desk "
        "on the Pro account. Other sessions send it [peer-ask] research requests. Handle them as "
        "rules/reference/pro-offload.md says: read-only, reply to the sender's from address, "
        "conclusion first, a source for every finding."),
}


def role():
    return namer.ROLES.get(namer.name_prefix())


def lock_path(r):
    # One claim file per role, so a pro-claude claim never holds off a host-ops claim.
    return os.environ.get("HOST_OPS_CLAIM_LOCK") or os.path.join(registry_dir(), "..", f"{r}-claim.json")


def recently_claimed_by_other(session_id, now, r):
    try:
        claim = json.load(open(lock_path(r)))
    except (OSError, ValueError):
        return False
    return claim.get("sessionId") != session_id and now - float(claim.get("at", 0)) < CLAIM_WINDOW


def should_claim(payload, now):
    """The role name this session should take now, or None."""
    if in_container():
        return None
    r = role()
    if not r:
        return None
    session_id = payload.get("session_id")
    if not session_id or r in namer.live_names():
        return None
    own = own_entry(session_id)
    if not own:
        return None
    home = os.environ.get("CLAUDE_SESSION_NAME_HOME") or os.path.expanduser("~")
    cwd = own.get("cwd") or payload.get("cwd") or ""
    if os.path.realpath(cwd) == os.path.realpath(home):
        return None
    name = own.get("name") or ""
    if own.get("nameSource") == "user" and not name.startswith(namer.name_prefix() + "-"):
        return None
    return None if recently_claimed_by_other(session_id, now, r) else r


def main():
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    now = float(os.environ.get("HOST_OPS_CLAIM_NOW") or time.time())
    r = should_claim(payload, now)
    if not r:
        return 0
    try:
        with open(lock_path(r), "w") as f:
            json.dump({"sessionId": payload["session_id"], "at": now}, f)
    except OSError:
        pass
    system_message, context = TOLD[r]
    print(json.dumps({
        "systemMessage": system_message,
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "sessionTitle": r,
            "additionalContext": context,
        },
    }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
