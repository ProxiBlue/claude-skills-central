#!/usr/bin/env python3
"""craftready-event-tick: turn the Craft Ready event calendar into content work (owner ask 2026-12-26).

Pipeline the owner asked for: full ticket -> PB Product (Paperclip) team + focus groups assess -> ticket
adjusted to the feedback -> ready to code -> built on its own worktree and preview site -> owner approves.

Each run does three things:
  fire       Read the Nextcloud calendar `craft-ready-events`. An event whose "Start demos" entry is
             `trigger_days_before_start` days away or closer gets ONE full GitHub issue in the project repo
             (label `event-content`) and an email to the owner. At most `max_new_per_day`, majors first.
             The PB Product sync (*/10) then mirrors it, triages it and asks the focus panel, on its own.
  follow-up  For every ticket this tick filed: once the triage comment carries the panel result, ask a Craft
             Ready session to adjust and finalise the ticket. A session already open gets a chat thread; with
             none open, one is started in tmux and the owner is emailed how to attach. `ready-to-code` on
             the ticket = final (one email), after that the project's idle tick builds it.
  deadline   Every event ticket gets a GitHub milestone due `live_days_before_event` days before the event: the day
             the work must be LIVE, so people can still use it to make something in time (owner, 2026-12-28).
             The PB Product sync ranks by that date. A milestone the owner set by hand is left alone.
The host never writes project code: it files the ticket and nudges; the project session does the rest.

  craftready-event-tick.py run [--live] [--today YYYY-MM-DD] [--ics FILE] [--no-email]
  craftready-event-tick.py status [--today YYYY-MM-DD] [--ics FILE]
  craftready-event-tick.py sample-email EVENT_ID [--send] [--ics FILE]
  craftready-event-tick.py events [--today YYYY-MM-DD] [--ics FILE]        every event + where it stands, as JSON
  craftready-event-tick.py fire EVENT_KEY [--no-email] [--dry-run] [--ics FILE]
                                         file ONE event's ticket now, on the owner's say-so: the ticket
                                         dashboard's "Make now" button. Ignores `fire_enabled`, the daily cap
                                         and the date window; refuses an event that is past or already filed.

Without --live (and without "live": true in the config) `run` only prints what it would do. Config:
~/.config/craftready-event-tick.json ("fire_enabled": false holds new events, follow-up still runs).
State: ~/.local/state/craftready-event-tick/state.json. Exit: 0 ok, 2 calendar unreadable, 3 a step failed.
"""
from __future__ import annotations

import argparse
import datetime as dt
import html
import json
import os
import re
import shutil
import subprocess
import sys
import time

DEFAULTS = {
    "live": False,
    "fire_enabled": True,              # False = file no new event tickets, only follow up the filed ones
    "repo": "ProxiBlue/pdftovec",
    "labels": ["enhancement", "event-content"],
    "container": "ddev-pdftovec-web",
    "project_dir": "~/workspace/proxiblue/PdfToVec",
    "tmux_session": "pdftovec-events",
    "tmux_boot_seconds": 40,
    "trigger_days_before_start": 14,   # fire this many days before the "Start demos" entry
    "live_days_before_event": 14,      # the work must be live this long before the event (the ticket's deadline)
    "min_days_to_event": 17,           # closer than this = too late, skip: the 14 above + 3 to build and approve
    "max_new_per_day": 1,
    "ideas_cap": {"1": 3, "2": 2, "3": 1},   # ideas handed over per event size
    "ssh": ["ssh", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
            "-i", "~/.ssh/id_ed25519", "hassio@10.0.0.103"],
    "occ_export": "sudo docker exec -u www-data home-nextcloud-app-1 php occ calendar:export "
                  "'Lucas van Staden' craft-ready-events",
    "chatroom_url": "http://127.0.0.1:7476",
    "chatroom_to": "container-pdftovec",
    "env_file": "~/.config/monitor-notify.env",   # Resend key + sender + recipient (shared with job-scout)
    "subject_prefix": "[craft-ready-events]",
}
CONFIG_PATH = os.path.expanduser("~/.config/craftready-event-tick.json")
STATE_PATH = os.path.expanduser("~/.local/state/craftready-event-tick/state.json")
# What each event is and how it usually looks, by event id without the year. Shown on the ticket dashboard.
ABOUT_PATH = os.path.join(os.path.dirname(os.path.realpath(__file__)), "craftready-event-about.json")
TIER = {"Major": 1, "Mid-size": 2, "Small": 3}
UID_RE = re.compile(r"^craftready-(\d{4})-(.+?)(-start)?@craftready-events$")


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    if os.path.exists(CONFIG_PATH):
        with open(CONFIG_PATH) as fh:
            cfg.update(json.load(fh))
    return cfg


def load_state() -> dict:
    if os.path.exists(STATE_PATH):
        with open(STATE_PATH) as fh:
            return json.load(fh)
    return {}


def load_about() -> dict:
    """{event id: {"about", "look"}}. The summaries are extra: a missing or broken file never stops the calendar."""
    try:
        with open(ABOUT_PATH, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError) as exc:
        print(f"event summaries not readable: {exc}", file=sys.stderr)
        return {}


def save_state(state: dict) -> None:
    os.makedirs(os.path.dirname(STATE_PATH), exist_ok=True)
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(state, fh, indent=1, sort_keys=True)
    os.replace(tmp, STATE_PATH)


# ----------------------------------------------------------------------------- calendar
def fetch_ics(cfg: dict) -> str:
    cmd = [os.path.expanduser(a) for a in cfg["ssh"]] + [cfg["occ_export"]]
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=90)
    if out.returncode != 0 or "BEGIN:VCALENDAR" not in out.stdout:
        raise RuntimeError(f"calendar export failed (rc {out.returncode}): {out.stderr.strip()[-300:]}")
    return out.stdout


def _unescape(s: str) -> str:
    return re.sub(r"\\([nN,;\\])", lambda m: "\n" if m.group(1) in "nN" else m.group(1), s)


def parse_events(ics: str) -> dict:
    """Return {key: event} where key = '<year>-<id>'. Pairs each event with its 'Start demos' entry."""
    text = re.sub(r"\r?\n[ \t]", "", ics.replace("\r\n", "\n"))
    events: dict = {}
    for block in text.split("BEGIN:VEVENT")[1:]:
        props = {}
        for line in block.split("END:VEVENT")[0].splitlines():
            name, sep, value = line.partition(":")
            if sep:
                props[name.split(";")[0]] = value
        m = UID_RE.match(props.get("UID", ""))
        if not m or "DTSTART" not in props:
            continue
        cats = [c.strip() for c in _unescape(props.get("CATEGORIES", "")).split(",")]
        is_start = "Start" in cats
        key = f"{m.group(1)}-{m.group(2)}{'' if is_start or not m.group(3) else m.group(3)}"
        day = dt.datetime.strptime(props["DTSTART"][:8], "%Y%m%d").date()
        ev = events.setdefault(key, {"key": key})
        if is_start:
            ev["start"] = day
            continue
        desc = _unescape(props.get("DESCRIPTION", ""))
        ideas, lines = [], desc.splitlines()
        for i, line in enumerate(lines):
            if line.startswith("- "):
                url = lines[i + 1].strip() if i + 1 < len(lines) and lines[i + 1].strip().startswith("http") else ""
                ideas.append({"text": line[2:].strip(), "url": url})
        notes = desc.split("\n\nDemo ideas:")[0].splitlines()[2:]
        ev.update({
            "name": _unescape(props.get("SUMMARY", key)),
            "date": day,
            "tier": next((TIER[c] for c in cats if c in TIER), 3),
            "region": next((c for c in cats if c in ("US + UK", "US", "UK")), ""),
            "notes": " ".join(n.strip() for n in notes if n.strip()),
            "ideas": ideas,
        })
    return {k: e for k, e in events.items() if "date" in e and "start" in e}


def classify(events: dict, state: dict, cfg: dict, today: dt.date) -> tuple[list, list, list]:
    """(due, too_late, upcoming): due = fire now, sorted majors first then nearest event."""
    due, late, upcoming = [], [], []
    for ev in events.values():
        if ev["key"] in state or ev["date"] < today:
            continue
        fire_on = ev["start"] - dt.timedelta(days=cfg["trigger_days_before_start"])
        ev["fire_on"], ev["days_to_event"] = fire_on, (ev["date"] - today).days
        if fire_on > today:
            upcoming.append(ev)
        elif ev["days_to_event"] < cfg["min_days_to_event"]:
            late.append(ev)
        else:
            due.append(ev)
    due.sort(key=lambda e: (e["tier"], e["date"]))
    upcoming.sort(key=lambda e: e["fire_on"])
    return due, late, upcoming


# ----------------------------------------------------------------------------- ticket
def fmt(day: dt.date) -> str:
    return f"{day.day} {day.strftime('%b %Y')}"


SIZE = {1: "major", 2: "mid-size", 3: "small"}


def deadline(ev: dict, cfg: dict) -> dt.date:
    """The day the event's work must be live for customers."""
    return ev["date"] - dt.timedelta(days=cfg["live_days_before_event"])


def ticket(ev: dict, cfg: dict) -> tuple[str, str]:
    """Title and full body of the event ticket."""
    cap = cfg["ideas_cap"].get(str(ev["tier"]), 1)
    ideas, rest = ev["ideas"][:cap], ev["ideas"][cap:]
    lines = [
        "## Where this comes from",
        "",
        "Filed by the host event tick from the event calendar (Nextcloud `craft-ready-events`). Owner, 2026-12-26:",
        "",
        "> when a calendar event is 2 weeks away, we start making videos and example of the items we want to "
        "promote, IN the theme/style of the event. [...] each of those need to be on own worktree with own "
        "preview site [...] I'd like most of this automated, with me looking and approving results/outcomes.",
        "",
        "## The event",
        "",
        f"- **{ev['name']}**: {fmt(ev['date'])}, {ev['days_to_event']} days from the day this was filed.",
        f"- Where: {ev['region']}. Size: {SIZE[ev['tier']]}.",
        f"- Window to publish themed demos opens: {fmt(ev['start'])}.",
        f"- **Must be live by {fmt(deadline(ev, cfg))}** ({cfg['live_days_before_event']} days before the event, so "
        "people have time to make it). Approval, merge and deploy come before that date.",
    ]
    if ev["notes"]:
        lines.append(f"- Calendar note: {ev['notes']}")
    lines += ["", "## What to make", "",
              "Themed examples and videos of the tools below, in the style of this event:", ""]
    lines += [f"{n}. {i['text']}" + (f" ({i['url']})" if i["url"] else "") for n, i in enumerate(ideas, 1)]
    if rest:
        lines += ["", "Also on the calendar, not in this round unless the panel prefers them:", ""]
        lines += [f"- {i['text']}" for i in rest]
    lines += [
        "",
        "Per idea:",
        "- A finished, themed example made with the tool as it is on `live` (real output, watermarked previews).",
        "- Where it fits: a ready-made themed file visitors can download (as the Lunar New Year themes, #353).",
        "- A guide video and a Short per the channel rules (finished project in the first two seconds, voiced "
        "with the local voice), recorded from the committed build.",
        "- Pins and a short post where the project normally makes them.",
        "",
        "## Rules that apply",
        "",
        "- Free until download; open use until download; every preview watermarked.",
        "- US spelling, visual first, design system tokens, no trademarked names, teams or characters.",
        "- No new prices or price changes without the owner.",
        "- Own worktree and branch, own preview site with the branch name in the URL.",
        "- Nothing merged, deployed, uploaded or published before the owner approves: finish with READY TO MERGE "
        "(preview URL + video paths).",
        "",
        "## For triage and the focus panel",
        "",
        "1. Which of the ideas would this event's makers actually use or pay for? Drop the weak ones.",
        "2. What is missing: a theme, a size, a material, a wording that people expect for this event?",
        "3. Any cultural or wording risk for the US or UK audience?",
        "4. Does any idea need new code, or is it content only with today's tools? Split code work into its own "
        "ticket if so.",
        "",
        "## Process (owner, 2026-12-26)",
        "",
        "1. PB Product team assesses; a set of focus groups assesses the details.",
        "2. A Craft Ready session rewrites this ticket to that feedback (this section and the owner quote stay).",
        "3. Once final it is marked ready to code, then built.",
        "",
        f"<!-- craftready-event-tick key={ev['key']} -->",
    ]
    return f"Event content: {ev['name']} ({fmt(ev['date'])}): themed examples and videos", "\n".join(lines)


def load_env(path: str) -> dict:
    p = os.path.expanduser(path)
    if not os.path.exists(p):
        return {}
    out = subprocess.run(["bash", "-c", f'set -a; . "{p}" >/dev/null 2>&1; env -0'], capture_output=True, timeout=20)
    return dict(kv.decode(errors="replace").partition("=")[::2] for kv in out.stdout.split(b"\0") if kv)


def gh(args: list, stdin: str | None = None) -> str:
    env = dict(os.environ)
    if not env.get("GH_TOKEN") and not env.get("GITHUB_TOKEN"):      # cron never sources ~/.bashrc
        tok = load_env("~/.config/secrets.env").get("GH_TOKEN")
        if tok:
            env["GH_TOKEN"] = tok
    exe = shutil.which("gh") or os.path.expanduser("~/.poetry/bin/gh")
    out = subprocess.run([exe, *args], input=stdin, capture_output=True, text=True, timeout=90, env=env)
    if out.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])} failed: {out.stderr.strip()[-300:]}")
    return out.stdout


def file_issue(cfg: dict, title: str, body: str) -> int:
    args = ["issue", "create", "-R", cfg["repo"], "--title", title, "--body-file", "-"]
    for label in cfg["labels"]:
        args += ["--label", label]
    url = gh(args, stdin=body).strip().splitlines()[-1]
    return int(url.rsplit("/", 1)[-1])


def set_deadline(cfg: dict, ev: dict, number: int, ours: bool = False) -> str | None:
    """Give the ticket the event's milestone. Returns the date now in force, None for a closed ticket. `ours` = the
    milestone it carries was set by this tick, so it may be replaced when the event moved."""
    due = str(deadline(ev, cfg))
    now = json.loads(gh(["issue", "view", str(number), "-R", cfg["repo"], "--json", "state,milestone"]))
    if now["state"] != "OPEN":
        return None
    has = str((now.get("milestone") or {}).get("dueOn") or "")[:10]
    if has and not ours:
        return has
    title, path = f"{ev['name']} ({fmt(ev['date'])})", f"repos/{cfg['repo']}/milestones"
    known = json.loads(gh(["api", f"{path}?state=all&per_page=100&sort=due_on&direction=desc"]))
    if not any(m["title"] == title for m in known):
        gh(["api", path, "-X", "POST", "--input", "-"], stdin=json.dumps({
            "title": title, "due_on": f"{due}T12:00:00Z",
            "description": f"Event {ev['date']}. Must be live by {due}, {cfg['live_days_before_event']} days before it."}))
    gh(["issue", "edit", str(number), "-R", cfg["repo"], "--milestone", title])
    return due


def deadlines(cfg: dict, state: dict, events: dict, live: bool, out=None) -> int:
    """Every filed, still open event ticket carries its deadline. Retried each run until it is set."""
    rc = 0
    for key, st in sorted(state.items()):
        # a side ticket ('2027-lunar-new-year-moon-lightbox') belongs to the event its key starts with
        ev = events.get(key) or next((events[k] for k in sorted(events, key=len, reverse=True) if key.startswith(k + "-")), None)
        if not st.get("issue") or st.get("closed") or not ev or st.get("deadline_for") == str(ev["date"]):
            continue
        print(f"  #{st['issue']} {key}: deadline {deadline(ev, cfg)}", file=out or sys.stdout)
        if not live:
            continue
        try:
            got = set_deadline(cfg, ev, st["issue"], ours=st.get("deadline_by") == "tick")
        except (RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as exc:
            print(f"    ERROR: {exc}", file=sys.stderr)
            rc = 3
            continue
        note_deadline(st, ev, cfg, got)
    return rc


def note_deadline(st: dict, ev: dict, cfg: dict, got: str | None) -> None:
    st["deadline_for"] = str(ev["date"])
    if got:
        st["deadline"], st["deadline_by"] = got, "tick" if got == str(deadline(ev, cfg)) else "owner"


def issue_stage(cfg: dict, number: int) -> str:
    """closed | final (ready-to-code) | feedback (panel result in the triage comment) | triaged | waiting."""
    data = json.loads(gh(["issue", "view", str(number), "-R", cfg["repo"], "--json", "state,labels,comments"]))
    if data["state"] != "OPEN":
        return "closed"
    if "ready-to-code" in [label["name"] for label in data["labels"]]:
        return "final"
    triage = next((c["body"] for c in data["comments"] if "<!-- pb-product-triage -->" in c["body"]), "")
    if re.search(r"\|\s*Focus panel\s*\|\s*(appeal|would)", triage):
        return "feedback"
    return "triaged" if triage else "waiting"


# ----------------------------------------------------------------------------- nudging a project session
def open_thread(cfg: dict, subject: str, body: str) -> str:
    payload = json.dumps({"to": cfg["chatroom_to"], "subject": subject, "body": body})
    out = subprocess.run(
        ["curl", "-sS", "--max-time", "20", "-X", "POST", f"{cfg['chatroom_url']}/api/threads",
         "-H", "Content-Type: application/json", "-H", "X-PB-Chatroom-Participant: host-auto", "-d", "@-"],
        input=payload, capture_output=True, text=True, timeout=30)
    try:
        return json.loads(out.stdout)["id"]
    except (ValueError, KeyError):
        raise RuntimeError(f"chatroom thread failed: {out.stdout[:200]} {out.stderr[:200]}") from None


def session_open(cfg: dict) -> bool:
    """True when an interactive Claude session runs in the project container (headless `-p` runs do not count)."""
    out = subprocess.run(["docker", "exec", cfg["container"], "pgrep", "-a", "-x", "claude"],
                         capture_output=True, text=True, timeout=30)
    return any(" -p " not in f"{line} " and "--print" not in line for line in out.stdout.splitlines() if line.strip())


def adjust_prompt(cfg: dict, number: int) -> str:
    return (f"Event ticket #{number} ({cfg['repo']}): PB Product triage and the focus panel result are in. "
            "Owner process, 2026-12-26: rewrite the ticket body to that feedback (keep the owner quote and the "
            "Process section), answer or mark each open question, then get it to ready-to-code through the "
            "triage (the sync owns that label). Do not build it in this step. Nothing is published without the "
            "owner. When done, add a ticket comment starting 'FINAL for build' with what changed.")


def start_tmux_session(cfg: dict, prompt: str) -> str:
    """Start an interactive Claude session for the project in a detached tmux session. Returns the attach command."""
    name = cfg["tmux_session"]
    env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE") and k != "TMUX"}
    env.setdefault("TERM", "xterm-256color")
    env["SCREEN_NO_AUTO"] = "1"

    def tmux(*args):
        return subprocess.run(["tmux", *args], capture_output=True, text=True, timeout=30, env=env)

    if tmux("has-session", "-t", name).returncode != 0:
        made = tmux("new-session", "-d", "-s", name, "-n", name, "-x", "200", "-y", "50",
                    "-c", os.path.expanduser(cfg["project_dir"]), "ddev claude")
        if made.returncode != 0:
            raise RuntimeError(f"tmux new-session failed: {made.stderr.strip()[:200]}")
        tmux("set-option", "-t", name, "allow-rename", "off")
        time.sleep(cfg["tmux_boot_seconds"])
    tmux("send-keys", "-t", name, "-l", prompt)
    time.sleep(1)
    tmux("send-keys", "-t", name, "Enter")
    return f"tmux attach -t {name}"


# ----------------------------------------------------------------------------- email
def send_email(cfg: dict, subject: str, text: str) -> bool:
    env = load_env(cfg["env_file"])
    key, to, sender = env.get("RESEND_API_KEY"), env.get("NOTIFY_EMAIL_TO"), env.get("RESEND_FROM_EMAIL")
    if not (key and to and sender):
        print("email: RESEND_API_KEY / NOTIFY_EMAIL_TO / RESEND_FROM_EMAIL missing; skipped", file=sys.stderr)
        return False
    body = "".join(f"<p>{html.escape(par).replace(chr(10), '<br>')}</p>" for par in text.split("\n\n"))
    body = re.sub(r"(https://[^\s<]+)", r'<a href="\1">\1</a>', body)
    payload = json.dumps({"from": sender, "to": [to], "subject": f"{cfg['subject_prefix']} {subject}",
                          "text": text, "html": body})
    out = subprocess.run(
        ["curl", "-sS", "--max-time", "30", "-X", "POST", "https://api.resend.com/emails",
         "-H", f"Authorization: Bearer {key}", "-H", "Content-Type: application/json", "-d", "@-",
         "-w", "\n%{http_code}"], input=payload, capture_output=True, text=True, timeout=40)
    code = out.stdout.rsplit("\n", 1)[-1]
    if code not in ("200", "201"):
        print(f"email: resend HTTP {code} {out.stdout[:200]}", file=sys.stderr)
        return False
    return True


def issue_url(cfg: dict, number: int | None) -> str:
    return f"https://github.com/{cfg['repo']}/issues/{number}" if number else "(sample: no ticket filed)"


def fired_email(ev: dict, cfg: dict, number: int | None) -> tuple[str, str]:
    ideas = ev["ideas"][: cfg["ideas_cap"].get(str(ev["tier"]), 1)]
    text = "\n".join([
        f"{ev['name']} is on {fmt(ev['date'])}, {ev['days_to_event']} days from now ({ev['region']}).",
        f"The window to publish themed demos opens {fmt(ev['start'])}. It must be live by {fmt(deadline(ev, cfg))}.",
        "",
        f"The ticket for its themed examples and videos is filed: {issue_url(cfg, number)}",
        *[f"  - {i['text']}" for i in ideas],
        "",
        "Next, without you: the PB Product team and the focus panel assess it, a Craft Ready session rewrites the "
        "ticket to their feedback, and it is marked ready to code. You get one more email at that point.",
        "",
        "What comes back to you: READY TO MERGE with the preview link and the videos. Nothing is merged, uploaded "
        "or published before you approve it.",
        *(["", f"Calendar note: {ev['notes']}"] if ev["notes"] else []),
    ])
    return f"{ev['name']} in {ev['days_to_event']} days ({fmt(ev['date'])}): ticket filed", text


# ----------------------------------------------------------------------------- commands
def get_events(args, cfg) -> dict:
    ics = open(args.ics).read() if args.ics else fetch_ics(cfg)
    return parse_events(ics)


def follow_up(cfg: dict, state: dict, today: dt.date, live: bool, no_email: bool) -> int:
    rc = 0
    for key, st in sorted(state.items()):
        number = st.get("issue")
        if not number or st.get("final") or st.get("closed"):
            continue
        try:
            stage = issue_stage(cfg, number)
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            print(f"  #{number}: ERROR {exc}", file=sys.stderr)
            rc = 3
            continue
        print(f"  #{number} {key}: {stage}" + (" (adjust asked " + st["adjust_asked"] + ")" if st.get("adjust_asked") else ""))
        if stage == "closed":
            if live:
                st["closed"] = str(today)
        elif stage == "final":
            if live:
                st["final"] = str(today)
                if not no_email:
                    send_email(cfg, f"#{number} is final and ready to code", "\n".join([
                        f"The event ticket {issue_url(cfg, number)} went through the PB Product team and the focus "
                        "panel, was rewritten to their feedback, and is now marked ready to code.",
                        "",
                        "The Craft Ready idle tick builds it on its own branch. You get READY TO MERGE with the "
                        "preview link and videos; nothing is published before you approve it."]))
        elif stage == "feedback" and not st.get("adjust_asked"):
            prompt = adjust_prompt(cfg, number)
            try:
                if session_open(cfg):
                    print("    session open -> chat thread asking it to adjust and finalise")
                    if live:
                        st["adjust_thread"] = open_thread(cfg, f"Event ticket #{number}: feedback is in, adjust + finalise", prompt)
                else:
                    print(f"    no session open -> start tmux session {cfg['tmux_session']} and email attach details")
                    if live:
                        attach = start_tmux_session(cfg, prompt)
                        st["tmux"] = attach
                        if not no_email:
                            send_email(cfg, f"#{number}: feedback is in, Craft Ready session started", "\n".join([
                                f"The PB Product team and the focus panel have answered on {issue_url(cfg, number)}.",
                                "No Craft Ready session was open, so one was started in tmux to rewrite the ticket "
                                "to that feedback and get it ready to code.",
                                "",
                                f"Connect on multivac:  {attach}",
                                "Detach again with Ctrl-a d. The session keeps running."]))
                if live:
                    st["adjust_asked"] = str(today)
            except (RuntimeError, subprocess.TimeoutExpired) as exc:
                print(f"    ERROR: {exc}", file=sys.stderr)
                rc = 3
    return rc


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("run", "status", "sample-email", "events", "fire"):
        sp = sub.add_parser(name)
        sp.add_argument("--ics", help="read this .ics file instead of Nextcloud")
        sp.add_argument("--today", help="pretend today is YYYY-MM-DD")
        if name == "run":
            sp.add_argument("--live", action="store_true")
            sp.add_argument("--no-email", action="store_true")
        if name == "sample-email":
            sp.add_argument("event_id")
            sp.add_argument("--send", action="store_true")
        if name == "fire":
            sp.add_argument("event_key", help="'<year>-<id>' as `events` prints it, or just the id")
            sp.add_argument("--no-email", action="store_true")
            sp.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    cfg, state = load_config(), load_state()
    today = dt.date.fromisoformat(args.today) if args.today else dt.date.today()
    try:
        events = get_events(args, cfg)
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as exc:
        print(f"[{today}] ERROR: {exc}", file=sys.stderr)
        return 2
    due, late, upcoming = classify(events, state, cfg, today)

    if args.cmd == "events":
        status = {e["key"]: s for s, rows in (("due", due), ("late", late), ("upcoming", upcoming)) for e in rows}
        rows, about = [], load_about()
        for ev in sorted(events.values(), key=lambda e: e["date"]):
            st = state.get(ev["key"]) or {}
            info = about.get(ev["key"].partition("-")[2]) or {}
            rows.append({
                "key": ev["key"], "name": ev["name"], "date": str(ev["date"]), "start": str(ev["start"]),
                "deadline": st.get("deadline") or str(deadline(ev, cfg)),
                "fireOn": str(ev["start"] - dt.timedelta(days=cfg["trigger_days_before_start"])),
                "days": (ev["date"] - today).days, "tier": ev["tier"], "size": SIZE[ev["tier"]],
                "region": ev["region"], "notes": ev["notes"], "ideas": ev["ideas"],
                "about": info.get("about", ""), "look": info.get("look", ""),
                "status": ("skipped" if st.get("skipped") else "filed" if st else
                           "past" if ev["date"] < today else status.get(ev["key"], "upcoming")),
                "issue": st.get("issue"), "issueUrl": issue_url(cfg, st["issue"]) if st.get("issue") else None,
                "fired": st.get("fired"), "final": st.get("final")})
        print(json.dumps({"today": str(today), "fireEnabled": bool(cfg["fire_enabled"]), "repo": cfg["repo"],
                          "minDaysToEvent": cfg["min_days_to_event"], "events": rows}))
        return 0

    if args.cmd == "fire":
        ev = next((e for e in events.values() if e["key"] == args.event_key), None) or next(
            (e for e in events.values() if e["key"].endswith("-" + args.event_key)), None)
        if not ev:
            print(json.dumps({"ok": False, "error": f"no event with key {args.event_key}"}))
            return 1
        if (state.get(ev["key"]) or {}).get("issue"):
            number = state[ev["key"]]["issue"]
            print(json.dumps({"ok": False, "error": f"already filed as #{number}", "issue": number,
                              "issueUrl": issue_url(cfg, number)}))
            return 1
        if ev["date"] < today:
            print(json.dumps({"ok": False, "error": f"{ev['name']} was on {ev['date']}"}))
            return 1
        ev.setdefault("days_to_event", (ev["date"] - today).days)
        ev.setdefault("fire_on", ev["start"] - dt.timedelta(days=cfg["trigger_days_before_start"]))
        title, body = ticket(ev, cfg)
        if args.dry_run:
            print(json.dumps({"ok": True, "dryRun": True, "key": ev["key"], "title": title, "bodyChars": len(body)}))
            return 0
        try:
            number = file_issue(cfg, title, body)
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            print(json.dumps({"ok": False, "error": str(exc)[:400]}))
            return 3
        emailed = False if args.no_email else send_email(cfg, *fired_email(ev, cfg, number))
        state[ev["key"]] = {"fired": str(today), "issue": number, "emailed": emailed,
                            "note": "filed from the dashboard's Make now button"}
        save_state(state)
        deadlines(cfg, {ev["key"]: state[ev["key"]]}, events, True, out=sys.stderr)   # stdout is the JSON answer
        save_state(state)
        print(json.dumps({"ok": True, "key": ev["key"], "issue": number, "issueUrl": issue_url(cfg, number),
                          "title": title, "emailed": emailed}))
        return 0

    if args.cmd == "sample-email":
        ev = next((e for e in events.values() if e["key"].endswith(args.event_id)), None)
        if not ev:
            print(f"no event with id {args.event_id}", file=sys.stderr)
            return 1
        ev.setdefault("days_to_event", (ev["date"] - today).days)
        subject, text = fired_email(ev, cfg, None)
        print(f"Subject: {cfg['subject_prefix']} SAMPLE {subject}\n\n{text}")
        if args.send:
            print("sent" if send_email(cfg, f"SAMPLE {subject}", text) else "NOT sent")
        return 0

    if args.cmd == "status":
        print(f"today {today} · {len(events)} events · in state {len(state)} · due {len(due)} · too late {len(late)}")
        for key, st in sorted(state.items()):
            print(f"  FILED    {key:38} " + " ".join(f"{k}={v}" for k, v in st.items() if k != "note"))
        for label, rows in (("DUE", due), ("TOO LATE", late), ("NEXT", upcoming[:8])):
            for e in rows:
                print(f"  {label:8} {e['key']:38} tier {e['tier']} event {e['date']} fires {e['fire_on']}")
        return 0

    live = args.live or cfg["live"]
    print(f"[{dt.datetime.now().isoformat(timespec='minutes')}] {'LIVE' if live else 'DRY-RUN'}: {len(events)} events, "
          f"due {len(due)}, too late {len(late)}, in state {len(state)}, fire {'on' if cfg['fire_enabled'] else 'HELD'}")
    rc = max(follow_up(cfg, state, today, live, args.no_email), deadlines(cfg, state, events, live))
    for ev in late:
        print(f"  skip (only {ev['days_to_event']} days left): {ev['name']}")
        if live and cfg["fire_enabled"]:
            state[ev["key"]] = {"skipped": "too-late", "at": str(today)}
    room = cfg["max_new_per_day"] - sum(1 for st in state.values() if st.get("fired") == str(today))
    room = max(room, 0) if cfg["fire_enabled"] else 0
    for ev in due[:room]:
        title, body = ticket(ev, cfg)
        print(f"  fire: {ev['name']} ({ev['date']}, tier {ev['tier']})")
        if not live:
            print(f"    would file: {title}\n    would email: {fired_email(ev, cfg, 0)[0]}")
            continue
        try:
            number = file_issue(cfg, title, body)
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            print(f"    ERROR: {exc}", file=sys.stderr)
            rc = 3
            continue
        emailed = False if args.no_email else send_email(cfg, *fired_email(ev, cfg, number))
        state[ev["key"]] = {"fired": str(today), "issue": number, "emailed": emailed}
        print(f"    filed #{number} · emailed {emailed}")
        rc = max(rc, deadlines(cfg, {ev["key"]: state[ev["key"]]}, events, True))
    for ev in due[room:]:
        print(f"  waiting ({'fire held' if not cfg['fire_enabled'] else 'cap ' + str(cfg['max_new_per_day']) + '/day'}): "
              f"{ev['name']} ({ev['date']})")
    if live:
        save_state(state)
    return rc


if __name__ == "__main__":
    sys.exit(main())
