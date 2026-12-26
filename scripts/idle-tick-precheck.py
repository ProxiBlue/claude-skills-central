#!/usr/bin/env python3
"""Gate in front of an idle ticket ticker: wake the session only when there is work and it is free (host-tickets #13).

Why: the pdftovec hourly idle ticker ran as a cron inside a long-lived session, so every tick was a model call that
re-read the whole context before it could decide there was nothing to do. 21 of 42 sampled ticks were idle, at
$0.24-0.29 each (list price, cache warm). This script makes that decision with no model call.

  idle-tick-precheck.py --repo OWNER/REPO --session NAME [options]                check only
  idle-tick-precheck.py --repo OWNER/REPO --session NAME [options] -- CMD ARG...  run CMD when the tick should fire

A tick fires (WAKE) only when ALL hold; anything else is a SKIP:
  1. no earlier tick for this session is still running its wake command (lock);
  2. with --session: the session NAME is in the session registry with status "idle" (busy, waiting, shell, or
     absent = skip). Without it (headless: CMD starts a fresh session) only the lock guards overlap;
  3. the repo has at least one open ticket with --label (to build) or, with --plan-label, with that label (to
     plan) that nobody has claimed. Claimed means any of: an assignee;
     a comment line starting with a claim/status word (--claim-re; the triage bot's comment and the ticket
     flow's plan and panel comments are ignored);
     an open PR naming the ticket (#N in title/body, or N in its branch name);
     with --repo-path, a local branch naming the ticket that has commits ahead of --base.
Ticket flow (pdftovec #356, owner 2026-12-26): a ticket is planned (`ready-to-plan`), the focus panel reacts to the
plan (`ready-to-focus`), and only then is it built (`ready-to-code`). A ticket carrying `ready-to-plan` or
`ready-to-focus` is NEVER reported as buildable, whatever else it carries, and one carrying `ready-to-focus` is
never reported for planning (the panel has it).
The check is coarse on purpose: when unsure it wakes, and the session's own prompt still does the full claim check.
A check that cannot be made (gh fails, no registry, bad git base) is a FAIL: it never wakes.

Exit status
  check only:  0 WAKE, 1 SKIP, 2 FAIL
  with CMD:    CMD's own status on WAKE, 0 on SKIP, 2 on FAIL (so under cron-guard.sh only a broken check or a broken
               wake alerts; a quiet hour does not)

Every run appends one JSON line to ~/.claude/state/idle-tick-precheck.log (at, decision, reason, session, repo,
ready), so skipped wakes can be counted against the 12-11 sample.

Env: IDLE_TICK_REGISTRY (default ~/.claude/sessions), IDLE_TICK_STATE (default ~/.claude/state).
CMD gets IDLE_TICK_READY: the ticket numbers to build, space separated, and IDLE_TICK_PLAN: the ticket numbers
to plan (empty without --plan-label). With --plan-only the build list is empty and the run takes its own lock,
so a plan tick and a build tick can overlap (run the build tick without --plan-label then, or both would plan).
Example (cron, in the container that owns the ticker; the wake command is the owning session's choice):
  17 * * * * .../cron-guard.sh idle-tick .../idle-tick-precheck.py --repo ProxiBlue/pdftovec --session pdftovec-10 \
      --skip-issue 69 --exclude-label needs-owner --repo-path /var/www/html -- <wake command>
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

HOME = Path.home()
REG = Path(os.environ.get("IDLE_TICK_REGISTRY", str(HOME / ".claude" / "sessions")))
STATE = Path(os.environ.get("IDLE_TICK_STATE", str(HOME / ".claude" / "state")))
LOG = STATE / "idle-tick-precheck.log"
TRIAGE_MARK = "<!-- pb-product-triage -->"
# Comments that are never a claim: the triage bot's, and the ticket flow's plan and panel-feedback comments (their
# text is free prose and may well start a line with STATUS or WIP).
IGNORE_MARKS = (TRIAGE_MARK, "<!-- pb-plan -->", "<!-- pb-plan-panel -->")
PLAN_STAGE, FOCUS_STAGE = "ready-to-plan", "ready-to-focus"
CLAIM_RE = r"^\s*(CLAIMED|CLAIM|IN PROGRESS|IN-PROGRESS|WIP|STATUS|READY TO MERGE|MERGED|NOT MERGED)\b"
GH_TIMEOUT = 60


class CheckFailed(Exception):
    """A check could not be made. Never a reason to wake."""


# --- session ---------------------------------------------------------------
def own_pid_ns() -> str:
    try:
        return os.readlink("/proc/self/ns/pid")       # "pid:[4026531836]", the tail of a registry pidDomain
    except OSError:
        return ""


def pid_alive(pid) -> bool:
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except (PermissionError, OverflowError):
        return True
    except (TypeError, ValueError):
        return False
    return True


def session_status(name: str) -> str | None:
    """Status of the most recently updated registry entry called `name`; None when there is none."""
    if not REG.is_dir():
        raise CheckFailed(f"session registry {REG} not found")
    ns = own_pid_ns()
    best: tuple[float, str] | None = None
    for f in REG.glob("*.json"):
        try:
            d = json.loads(f.read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(d, dict) or (d.get("name") != name and d.get("sessionId") != name):
            continue
        # A pid can only be checked inside its own pid namespace; elsewhere (a container seen from the host) the
        # registry entry is taken at its word.
        if ns and str(d.get("pidDomain", "")).endswith(ns) and not pid_alive(d.get("pid")):
            continue
        stamp = float(d.get("statusUpdatedAt") or d.get("updatedAt") or 0)
        if best is None or stamp > best[0]:
            best = (stamp, str(d.get("status") or "unknown"))
    return best[1] if best else None


# --- tickets ---------------------------------------------------------------
def gh_json(args: list[str], what: str):
    try:
        r = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=GH_TIMEOUT)
    except (OSError, subprocess.SubprocessError) as e:
        raise CheckFailed(f"{what}: {e}") from e
    if r.returncode != 0:
        raise CheckFailed(f"{what}: {(r.stderr or r.stdout).strip()[:200] or f'exit {r.returncode}'}")
    try:
        data = json.loads(r.stdout)
    except ValueError as e:
        raise CheckFailed(f"{what}: output is not JSON") from e
    if not isinstance(data, list):
        raise CheckFailed(f"{what}: expected a list")
    return data


def names_ticket(n: int, text: str, hashed: bool) -> bool:
    pat = rf"#{n}(?!\d)" if hashed else rf"(?<!\d){n}(?!\d)"
    return re.search(pat, text or "") is not None


def git_base(path: str, base: str | None) -> str:
    for cand in ([base] if base else ["live", "main", "master"]):
        r = subprocess.run(["git", "-C", path, "rev-parse", "--verify", "--quiet", f"refs/heads/{cand}"],
                           capture_output=True, text=True)
        if r.returncode == 0:
            return cand
    raise CheckFailed(f"git base branch {base or 'live/main/master'} not found in {path}")


def branch_claims(path: str, base: str | None) -> list[tuple[str, int]]:
    """(branch, commits ahead of base) for every local branch."""
    b = git_base(path, base)
    r = subprocess.run(["git", "-C", path, "for-each-ref", "--format=%(refname:short)", "refs/heads"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise CheckFailed(f"git for-each-ref in {path}: {r.stderr.strip()[:200]}")
    out = []
    for br in r.stdout.split():
        if br == b:
            continue
        c = subprocess.run(["git", "-C", path, "rev-list", "--count", f"{b}..{br}"], capture_output=True, text=True)
        if c.returncode != 0:
            raise CheckFailed(f"git rev-list {b}..{br}: {c.stderr.strip()[:200]}")
        out.append((br, int(c.stdout.strip() or 0)))
    return out


def unclaimed(a, label: str, exclude: set[str]) -> list[int]:
    """Open tickets with `label`, none of `exclude`, no assignee and no claim comment."""
    issues = gh_json(["issue", "list", "--repo", a.repo, "--state", "open", "--label", label, "--limit", "200",
                      "--json", "number,title,labels,assignees,comments"], "gh issue list")
    claim = re.compile(a.claim_re, re.M)
    skip = set(a.skip_issue)
    cand: list[int] = []
    for it in issues:
        n = it.get("number")
        if not isinstance(n, int) or n in skip:
            continue
        names = {lb.get("name") for lb in it.get("labels") or []}
        if label not in names or exclude & names:
            continue
        if it.get("assignees"):
            continue
        bodies = [c.get("body") or "" for c in it.get("comments") or []]
        if any(claim.search(b) for b in bodies if not any(m in b for m in IGNORE_MARKS)):
            continue
        cand.append(n)
    return cand


def ready_tickets(a) -> tuple[list[int], list[int]]:
    """(tickets to build, tickets to plan). The second list is empty without --plan-label."""
    excl = set(a.exclude_label)
    build = [] if a.plan_only else unclaimed(a, a.label, excl | {PLAN_STAGE, FOCUS_STAGE, a.plan_label or PLAN_STAGE})
    plan = unclaimed(a, a.plan_label, excl | {FOCUS_STAGE}) if a.plan_label else []
    if not build and not plan:
        return [], []
    prs = gh_json(["pr", "list", "--repo", a.repo, "--state", "open", "--limit", "200",
                   "--json", "number,title,body,headRefName"], "gh pr list")
    ahead = [br for br, cnt in branch_claims(a.repo_path, a.base) if cnt > 0] if a.repo_path else []

    def free(n: int) -> bool:
        if any(names_ticket(n, f"{p.get('title') or ''}\n{p.get('body') or ''}", True)
               or names_ticket(n, p.get("headRefName") or "", False) for p in prs):
            return False
        return not any(names_ticket(n, br, False) for br in ahead)

    return sorted(n for n in build if free(n)), sorted(n for n in plan if free(n))


# --- run -------------------------------------------------------------------
def log(a, decision: str, reason: str, ready: list[int] | None = None, plan: list[int] | None = None) -> None:
    try:
        STATE.mkdir(parents=True, exist_ok=True)
        with open(LOG, "a") as fh:
            fh.write(json.dumps({"at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "decision": decision,
                                 "reason": reason, "session": a.session, "repo": a.repo, "ready": ready or [],
                                 "plan": plan or []}) + "\n")
    except OSError as e:
        print(f"idle-tick-precheck: log not written: {e}", file=sys.stderr)


def main() -> int:
    argv = sys.argv[1:]
    cmd: list[str] = []
    if "--" in argv:
        i = argv.index("--")
        argv, cmd = argv[:i], argv[i + 1:]
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--repo", required=True, help="OWNER/REPO holding the ticket queue")
    ap.add_argument("--session", help="registry name (or session id) of the session to wake; omit for a headless "
                                      "tick (CMD starts a fresh session; only the lock guards overlap)")
    ap.add_argument("--label", default="ready-to-code")
    ap.add_argument("--plan-label", help="also report tickets with this label, to be planned not built "
                                         "(ticket flow: ready-to-plan); CMD gets them in IDLE_TICK_PLAN")
    ap.add_argument("--exclude-label", action="append", default=[])
    ap.add_argument("--skip-issue", action="append", type=int, default=[], help="e.g. the ranked-queue issue itself")
    ap.add_argument("--claim-re", default=CLAIM_RE)
    ap.add_argument("--repo-path", help="local checkout: a branch naming a ticket, with commits, claims it")
    ap.add_argument("--base", help="base branch for --repo-path (default: live, else main, else master)")
    ap.add_argument("--plan-only", action="store_true",
                    help="report only --plan-label tickets, under a lock of its own: planning changes no file, so "
                         "it need not wait behind a build that holds the build lock for hours")
    a = ap.parse_args(argv)
    if a.plan_only and not a.plan_label:
        ap.error("--plan-only needs --plan-label")

    def skip(reason: str) -> int:
        print(f"SKIP: {reason}")
        log(a, "skip", reason)
        return 0 if cmd else 1

    STATE.mkdir(parents=True, exist_ok=True)
    key = (a.session or f"headless-{a.repo}") + (".plan" if a.plan_only else "")
    lock = open(STATE / f"idle-tick-precheck.{re.sub(r'[^A-Za-z0-9_.-]', '_', key)}.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return skip("previous tick still running")

    try:
        if a.session:                                # first: a busy session costs no API call
            status = session_status(a.session)
            if status is None:
                return skip(f"session {a.session} not found")
            if status != "idle":
                return skip(f"session {a.session} is {status}")
        ready, plan = ready_tickets(a)
    except CheckFailed as e:
        print(f"FAIL: {e} (no wake)", file=sys.stderr)
        log(a, "fail", str(e))
        return 2
    if not ready and not plan:
        labels = a.plan_label if a.plan_only else a.label + (f" or {a.plan_label}" if a.plan_label else "")
        return skip(f"no ready ticket in {a.repo} (label {labels})")

    def shown(ns: list[int]) -> str:
        return ", ".join(f"#{n}" for n in ns[:8]) + (f", +{len(ns) - 8} more" if len(ns) > 8 else "")
    parts = ([f"{len(ready)} ready ({shown(ready)})"] if ready else []) + \
            ([f"{len(plan)} to plan ({shown(plan)})"] if plan else [])
    reason = ", ".join(parts) + "; " + (f"session {a.session} idle" if a.session else "headless")
    print(f"WAKE: {reason}")
    log(a, "wake", reason, ready, plan)
    if not cmd:
        return 0
    sys.stdout.flush()
    try:
        env = {**os.environ, "IDLE_TICK_READY": " ".join(str(n) for n in ready),
               "IDLE_TICK_PLAN": " ".join(str(n) for n in plan)}
        return subprocess.run(cmd, check=False, env=env).returncode  # lock stays held until the wake command returns
    except OSError as e:
        print(f"FAIL: wake command: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
