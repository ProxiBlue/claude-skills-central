#!/usr/bin/env python3
"""Weekly reminder of parked research ideas -> chatroom thread (host-auto -> host).

Reads every episode in the Graphiti group `research_items` (via the graphiti MCP
on :8765, no Neo4j creds needed) and posts one list so parked ideas resurface in
the session inbox and the morning digest. Read-only on the graph.

Item conventions (Lucas 2026-11-26):
  - Episode name = "<stable title> — <short status note>". The title (text
    before the first " — ") is the item key.
  - Episode body carries one line "STATUS: <WORD> ..." where WORD is one of
      START-WHEN-IDLE  pick up when there is nothing else to do
      PARKED           waiting on something (hardware, a decision, a machine)
      ACTIVE           being worked on now
      DONE / DROPPED   finished or abandoned; left out of the reminder
  - Change an item's status = add a NEW episode to `research_items` with the
    SAME title and a new STATUS line. The newest episode per title wins.

Usage:
  research-items-reminder.py            post the thread
  research-items-reminder.py --dry-run  print the body, post nothing
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.request

sys.path.insert(
    0,
    os.path.expanduser("~/claude-plugins-central/seed/marketplaces/pb-graphiti/scripts"),
)
from graphiti_client import GraphitiClient  # noqa: E402

GROUP = "research_items"
GRAPHITI_URL = os.environ.get("PB_GRAPHITI_URL", "http://localhost:8765/mcp")
CHATROOM_URL = os.environ.get("PB_CHATROOM_REST_URL", "http://127.0.0.1:7476")
HIDE = {"DONE", "DROPPED"}
ORDER = ["START-WHEN-IDLE", "ACTIVE", "PARKED"]
STATUS_RE = re.compile(r"STATUS:\s*([A-Z][A-Z-]*[A-Z])")


def load_items() -> list[dict]:
    client = GraphitiClient(GRAPHITI_URL)
    client.initialize()
    res = client.call_tool("get_episodes", {"group_ids": [GROUP], "max_episodes": 500})
    episodes = res.get("result", res).get("episodes", []) if isinstance(res, dict) else []
    latest: dict[str, dict] = {}
    for ep in episodes:
        name = (ep.get("name") or "").strip()
        title = name.split(" — ", 1)[0].strip()
        if not title:
            continue
        if title not in latest or ep.get("created_at", "") > latest[title].get("created_at", ""):
            latest[title] = ep
    items = []
    for title, ep in latest.items():
        m = STATUS_RE.search(ep.get("content") or "")
        status = m.group(1) if m else "UNKNOWN"
        note = ep["name"].split(" — ", 1)[1].strip() if " — " in ep["name"] else ""
        items.append({"title": title, "status": status, "note": note,
                      "date": (ep.get("created_at") or "")[:10]})
    return items


def build_body(items: list[dict]) -> tuple[str, str] | None:
    shown = [i for i in items if i["status"] not in HIDE]
    if not shown:
        return None
    rank = {s: n for n, s in enumerate(ORDER)}
    shown.sort(key=lambda i: (rank.get(i["status"], len(ORDER)), i["date"]))
    lines = []
    current = None
    for i in shown:
        if i["status"] != current:
            current = i["status"]
            lines.append(f"\n{current}:")
        note = f" — {i['note']}" if i["note"] else ""
        lines.append(f"- {i['title']}{note} (since {i['date']})")
    counts = {}
    for i in shown:
        counts[i["status"]] = counts.get(i["status"], 0) + 1
    summary = ", ".join(f"{n} {s.lower()}" for s, n in counts.items())
    body = (
        "Weekly list of research ideas in Graphiti group `research_items`.\n"
        + "\n".join(lines)
        + "\n\nDetail: ask a session \"show research item <title>\" (queries research_items)."
        "\nChange status: tell a session \"mark <title> as start-when-idle / active / done / dropped\""
        " (adds a new episode with the same title; newest wins)."
    )
    return f"Research items: {summary}", body


def post(subject: str, body: str) -> None:
    data = json.dumps({"to": "host", "subject": subject, "body": body,
                       "discussion_type": "postmortem"}).encode()
    req = urllib.request.Request(
        f"{CHATROOM_URL}/api/threads", data=data, method="POST",
        headers={"Content-Type": "application/json", "X-PB-Chatroom-Participant": "host-auto"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        resp.read()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    built = build_body(load_items())
    if built is None:
        print("no open research items; nothing posted")
        return 0
    subject, body = built
    if args.dry_run:
        print(subject)
        print(body)
        return 0
    post(subject, body)
    print(f"posted: {subject}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
