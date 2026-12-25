#!/usr/bin/env python3
"""Daily Anthropic feature scout: new releases vs OUR tooling (Lucas 2026-11-26).

harness-release-watch.sh asks "will the new claude-code version break us?".
This asks the other question: "what did Anthropic ship that could replace or
improve something we built?" Example of what it catches: SendMessage/peer
messaging, which Lucas didn't know about.

Policy (Lucas): local is better than handing more to Anthropic; deterministic
(no AI) is better than AI. So:
  1. Fetch + parse + diff every source with plain code. Nothing new -> exit,
     no AI call, no post.
  2. Build a compact inventory of our setup from disk (hooks, scripts, cron,
     plugins, MCP servers, rules, memory index). Plain code.
  3. ONE headless `claude -p` (sonnet, no MCP, no session saved) only when
     there are new entries: judge fit against the inventory, local-first.
  4. Post one chatroom thread (host-auto -> host), retire the previous one,
     append verdicts to candidates.md so nothing is lost when a thread closes.

Sources: Claude Code CHANGELOG, API release notes, Claude apps release notes,
Agent SDK (py + ts) changelogs, docs llms.txt page lists (new doc page = new
feature), anthropic.com/news.

State: ~/monitor/feature-scout/  (state.json, inventory.md, reports/, candidates.md)
First run per source: seeds; catch-up window only (SCOUT_CATCHUP_DAYS=14 for
dated sources, SCOUT_CATCHUP_VERSIONS for versioned ones; llms.txt + news seed
silently).

Usage:
  anthropic-feature-scout.py              normal run (cron, via monitor.sh scout)
  anthropic-feature-scout.py --dry-run    print what would be sent/posted; state untouched
  anthropic-feature-scout.py --no-ai      deterministic list only (no claude call)
  anthropic-feature-scout.py --no-post    save state + report, skip the chatroom post
Env: SCOUT_FIXTURE_DIR=<dir> reads <source>.txt instead of fetching (tests).
     SCOUT_STATE_DIR overrides the state dir (tests).
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import html
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

HOME = Path.home()
STATE_DIR = Path(os.environ.get("SCOUT_STATE_DIR", HOME / "monitor/feature-scout"))
FIXTURES = os.environ.get("SCOUT_FIXTURE_DIR")
CHATROOM_URL = os.environ.get("PB_CHATROOM_REST_URL", "http://127.0.0.1:7476")
CATCHUP_DAYS = int(os.environ.get("SCOUT_CATCHUP_DAYS", "14"))
# cron PATH has no ~/.local/bin (same trap harness-release-watch.sh repairs)
_local_claude = HOME / ".local/bin/claude"
CLAUDE_BIN = os.environ.get("CLAUDE_BIN") or (str(_local_claude) if _local_claude.exists() else "claude")
SUBJECT_PREFIX = "Anthropic feature scout"
BODY_BUDGET = 8500  # chatroom max body is 10,000 chars; leave room for the footer
CSC = HOME / "claude-skills-central"

MONTHS = "January|February|March|April|May|June|July|August|September|October|November|December"
DATE_RE = re.compile(rf"^(?:#+\s*)?((?:{MONTHS}) \d{{1,2}}, 20\d\d)\s*$")
MDLINK_RE = re.compile(r"\[([^\]]+)\]\([^)]+\)")
# Changelog lines that announce a capability (fixes are harness-release-watch's job).
FEATURE_RE = re.compile(
    r"^(?:[A-Za-z][A-Za-z /]{0,20}:\s*)?(Added|New\b|Introduced|Claude can now|You can now|"
    r"Now supports|Supports? for|Support for)", re.I)
PLATFORM_ONLY_RE = re.compile(r"^(Windows|VS ?Code|JetBrains|macOS|iOS|Android)\s*:", re.I)
FIX_RE = re.compile(r"^(A fix\b|Fixed\b|We fixed\b|A bug\b)", re.I)
MOBILE_RE = re.compile(r"\b(iOS|Android|Claude Mobile|Apple Watch)\b")
# Never relevant to this setup (subscription, no gateway/3rd-party cloud, terminal only):
# dropped before the AI step so they cost nothing.
IRRELEVANT_RE = re.compile(
    r"Claude apps gateway|^Gateway:|\bBedrock\b|\bVertex\b|\bFoundry\b|GovCloud|Agent Platform|"
    r"Enterprise Analytics|Enterprise Admin Console|\bPerforce\b|\bVS ?Code\b|\bJetBrains\b|"
    r"organization webhooks|Linked billing|voice dictation", re.I)
NEWS_CATEGORIES = {"announcements", "features", "partnerships", "policy", "product",
                   "safeguards", "security", "research", "economic-futures"}

SOURCES = [
    {"name": "claude-code", "kind": "versioned", "catchup": 12,
     "url": "https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md"},
    {"name": "agent-sdk-py", "kind": "versioned", "catchup": 5,
     "url": "https://raw.githubusercontent.com/anthropics/claude-agent-sdk-python/main/CHANGELOG.md"},
    {"name": "agent-sdk-ts", "kind": "versioned", "catchup": 5,
     "url": "https://raw.githubusercontent.com/anthropics/claude-agent-sdk-typescript/main/CHANGELOG.md"},
    {"name": "api-notes", "kind": "dated_md",
     "url": "https://docs.claude.com/en/release-notes/api.md"},
    # 2026-12: the support.claude.com release-notes article 302s to claude.com/changelog
    # (one <article data-post> per entry). New name = fresh state, so the first run
    # seeds by date (CATCHUP_DAYS) instead of flooding from the old text-format ids.
    {"name": "apps-changelog", "kind": "changelog_html", "url": "https://claude.com/changelog"},
    {"name": "docs-code", "kind": "llms", "url": "https://code.claude.com/docs/llms.txt"},
    {"name": "docs-platform", "kind": "llms", "url": "https://docs.claude.com/llms.txt"},
    {"name": "news", "kind": "news", "url": "https://www.anthropic.com/news"},
]


# ---------------------------------------------------------------- fetch/parse
def fetch(src: dict) -> str | None:
    if FIXTURES:
        p = Path(FIXTURES) / f"{src['name']}.txt"
        return p.read_text() if p.exists() else None
    req = urllib.request.Request(src["url"], headers={"User-Agent": "feature-scout/1.0"})
    for _ in range(3):
        try:
            with urllib.request.urlopen(req, timeout=40) as r:
                return r.read().decode("utf-8", "replace")
        except Exception:
            continue
    return None


def eid(src: str, text: str) -> str:
    return hashlib.sha1(f"{src}\0{' '.join(text.split())}".encode()).hexdigest()[:16]


def bullets(lines: list[str]) -> list[str]:
    out = []
    for ln in lines:
        m = re.match(r"^[-*]\s+(.*\S)", ln)  # top-level bullets only
        if m:
            out.append(MDLINK_RE.sub(r"\1", m.group(1)))
    return out


def parse_versioned(text: str, src: dict) -> list[dict]:
    entries, section, buf = [], None, []
    order = 0

    def flush():
        nonlocal order
        if section is None:
            return
        # Keep-a-Changelog style ("### New Features" / "### Added") keeps every bullet
        # under that heading; flat lists (claude-code) keep "Added ..." style lines.
        sub = ""
        for ln in buf:
            h = re.match(r"^#{3,}\s+(.*)", ln)
            if h:
                sub = h.group(1)
                continue
            for b in bullets([ln]):
                b = b.replace("**", "")
                feature_sub = re.search(r"\b(New Features?|Features|Added)\b", sub, re.I)
                if (feature_sub or FEATURE_RE.match(b)) and not PLATFORM_ONLY_RE.match(b):
                    entries.append({"section": section, "rank": order, "text": b})
        order += 1

    for ln in text.splitlines():
        m = re.match(r"^##\s+v?(\d+\.\d+\.\d+\S*)", ln)
        if m:
            flush()
            section, buf = m.group(1), []
        elif section is not None:
            buf.append(ln)
    flush()
    return entries


def html_to_lines(raw: str) -> list[str]:
    t = re.sub(r"<script.*?</script>|<style.*?</style>", "", raw, flags=re.S)
    t = re.sub(r"<h[1-4][^>]*>", "\n## ", t)
    t = re.sub(r"<(li|p)[^>]*>", "\n- ", t)
    t = html.unescape(re.sub(r"<[^>]+>", "", t))
    return [ln.strip() for ln in t.splitlines() if ln.strip() and ln.strip() not in ("-", "##")]


def parse_dated(lines: list[str], src: dict) -> list[dict]:
    entries, date, buf = [], None, []

    def flush():
        if date is None:
            return
        for b in bullets(buf):
            if FIX_RE.match(b):
                continue
            if src["kind"] == "dated_html" and MOBILE_RE.search(b):
                continue
            entries.append({"section": date.isoformat(), "date": date, "text": b})

    for ln in lines:
        m = DATE_RE.match(ln.lstrip("- ").strip()) if ln.startswith(("#", "- ")) else None
        if m:
            flush()
            date = dt.datetime.strptime(m.group(1), "%B %d, %Y").date()
            buf = []
        elif date is not None:
            buf.append(ln)
    flush()
    return entries


def _html_text(s: str) -> str:
    return " ".join(html.unescape(re.sub(r"<[^>]+>", "", s)).split())


def parse_changelog_html(raw: str, src: dict) -> list[dict]:
    """claude.com/changelog: <article data-post> = <span>Dec 22, 2026</span> + <h2><a> title + <p> summary."""
    out = []
    for art in re.findall(r"<article\b[^>]*\bdata-post\b[^>]*>(.*?)</article>", raw, re.S):
        dm = re.search(r"<span[^>]*>\s*([A-Z][a-z]{2,8}\.? \d{1,2}, 20\d\d)\s*</span>", art)
        tm = re.search(r'<h2[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>', art, re.S)
        if not (dm and tm):
            continue
        ds = dm.group(1).replace(".", "")
        for fmt in ("%b %d, %Y", "%B %d, %Y"):
            try:
                d = dt.datetime.strptime(ds, fmt).date()
                break
            except ValueError:
                d = None
        if d is None:
            continue
        title = _html_text(tm.group(2))
        pm = re.search(r"<p[^>]*>(.*?)</p>", art, re.S)
        summary = _html_text(pm.group(1)) if pm else ""
        if FIX_RE.match(title) or MOBILE_RE.search(f"{title} {summary}"):
            continue
        href = tm.group(1)
        url = f"https://claude.com{href}" if href.startswith("/") else href
        text = f"{title}: {summary} <{url}>" if summary else f"{title} <{url}>"
        out.append({"section": d.isoformat(), "date": d, "text": text})
    return out


def parse_llms(text: str, src: dict) -> list[dict]:
    out = []
    for ln in text.splitlines():
        m = re.match(r"^- \[(.+?)\]\((\S+?)\)(?::\s*(.*))?$", ln.strip())
        if m:
            desc = f": {m.group(3)}" if m.group(3) else ""
            out.append({"section": "new doc page", "text": f"{m.group(1)} <{m.group(2)}>{desc}"})
    return out


def parse_news(text: str, src: dict) -> list[dict]:
    slugs = sorted(set(re.findall(r'href="/news/([a-z0-9-]+)"', text)) - NEWS_CATEGORIES)
    return [{"section": "news", "text": f"{s.replace('-', ' ')} <https://www.anthropic.com/news/{s}>"}
            for s in slugs]


def parse(src: dict, text: str) -> list[dict]:
    kind = src["kind"]
    if kind == "versioned":
        return parse_versioned(text, src)
    if kind == "dated_md":
        return parse_dated(text.splitlines(), src)
    if kind == "dated_html":
        return parse_dated(html_to_lines(text), src)
    if kind == "changelog_html":
        return parse_changelog_html(text, src)
    if kind == "llms":
        return parse_llms(text, src)
    return parse_news(text, src)


def diff_source(src: dict, entries: list[dict], st: dict) -> list[dict]:
    """Return unseen entries; update st[src] in place."""
    entries = [e for e in entries if not IRRELEVANT_RE.search(e["text"])]
    for e in entries:
        e["id"] = eid(src["name"], e["text"])
    rec = st.setdefault(src["name"], {"seen": [], "seeded": False})
    seen = set(rec["seen"])
    if not rec["seeded"]:
        if src["kind"] == "versioned":
            new = [e for e in entries if e["rank"] < src.get("catchup", 5)]
        elif src["kind"] in ("dated_md", "dated_html", "changelog_html"):
            cut = dt.date.today() - dt.timedelta(days=CATCHUP_DAYS)
            new = [e for e in entries if e["date"] >= cut]
        else:
            new = []  # llms / news: no dates -> seed silently
        rec["seeded"] = True
    else:
        new = [e for e in entries if e["id"] not in seen]
    # dedupe within this run (same bullet repeated in a page)
    uniq, ids = [], set()
    for e in new:
        if e["id"] not in ids:
            ids.add(e["id"])
            uniq.append(e)
    rec["seen"] = sorted(seen | {e["id"] for e in entries})
    return uniq


# ------------------------------------------------------------------ inventory
def first_comment(p: Path) -> str:
    try:
        for ln in p.read_text(errors="replace").splitlines()[:15]:
            s = ln.strip()
            if s.startswith("#!") or not s:
                continue
            if s.startswith("#") or s.startswith('"""'):
                s = s.lstrip('#" ').strip()
                if s:
                    return s[:140]
    except Exception:
        pass
    return ""


def build_inventory() -> str:
    out = ["# Our setup (auto-generated inventory, read from disk)"]

    def files(d: Path, title: str):
        if not d.is_dir():
            return
        out.append(f"\n## {title} ({d})")
        for p in sorted(d.iterdir()):
            if p.is_file() and ".test." not in p.name and p.suffix in (".sh", ".py", ""):
                out.append(f"- {p.name}: {first_comment(p)}")

    files(CSC / "hooks", "Hooks (PreToolUse/PostToolUse guards etc.)")
    files(CSC / "scripts", "Scripts")

    try:
        s = json.loads((HOME / ".claude/settings.json").read_text())
        out.append("\n## Enabled plugins\n" + "\n".join(f"- {k}" for k in s.get("enabledPlugins", {})))
    except Exception:
        pass
    seed = HOME / "claude-plugins-central/seed/marketplaces"
    if seed.is_dir():
        out.append("\n## Self-hosted plugin marketplace (seed)\n" +
                   "\n".join(f"- {p.name}" for p in sorted(seed.iterdir()) if p.is_dir()))
    try:
        cj = json.loads((HOME / ".claude.json").read_text())
        out.append("\n## MCP servers (user)\n" + "\n".join(f"- {k}" for k in cj.get("mcpServers", {})))
    except Exception:
        pass
    rules = sorted(p.relative_to(CSC / "rules").as_posix() for p in (CSC / "rules").rglob("*.md")) \
        if (CSC / "rules").is_dir() else []
    out.append("\n## Rules (always-on core + on-demand reference)\n" + "\n".join(f"- {r}" for r in rules))
    try:
        cron = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=10).stdout
        jobs = []
        for ln in cron.splitlines():
            if ln.strip().startswith("#") or not ln.strip():
                continue
            m = re.search(r"cron-guard\.sh\s+(\S+)|monitor\.sh\s+(\S+)", ln)
            sched = " ".join(ln.split()[:5])
            jobs.append(f"- {sched}  {m.group(1) or m.group(2) if m else ln.split()[5][:60]}")
        out.append("\n## Host cron jobs\n" + "\n".join(jobs))
    except Exception:
        pass
    mon = CSC / "scripts/monitor.sh"
    if mon.exists():
        m = re.search(r'JOBS="\n(.*?)\n"', mon.read_text(), re.S)
        if m:
            out.append("\n## monitor.sh jobs\n" + "\n".join(
                f"- {ln.split()[0]} ({ln.split()[-1]})" for ln in m.group(1).splitlines() if ln.strip()))
    mem = HOME / ".claude/projects/-home-lucas/memory/MEMORY.md"
    if mem.exists():
        out.append("\n## Project memory index (what we run and why)")
        for ln in mem.read_text().splitlines():
            m = re.match(r"^- \[(.+?)\]\(.+?\)\s*[—-]\s*(.*)$", ln)
            if m:
                out.append(f"- {m.group(1)} — {m.group(2)[:110]}")
    return "\n".join(out) + "\n"


# ------------------------------------------------------------------- AI judge
POLICY = """You are reviewing NEW Anthropic releases against one developer's self-hosted AI tooling
setup (inventory below). Find releases that could REPLACE or IMPROVE something in that setup.

Owner policy, apply strictly:
- Local and self-hosted beats moving work or data into Anthropic's cloud. Plugins/MCPs must be
  self-hosted copies; no auto-update. Flag any feature that would send data or control to the cloud.
- Deterministic (scripts, hooks, cron, no AI) beats AI. If a plain script already does it, or
  could, say KEEP LOCAL and do not recommend the feature.
- Never recommend metered API spend. The owner runs Claude Code on a subscription.
- Prefer a native harness feature over custom code ONLY when it removes maintenance or fixes a
  known pain without adding a new cloud dependency.
- Ignore enterprise-only, mobile-only, IDE-only and pure UI cosmetics unless they touch the setup.

Output format (markdown, terse). For each RELEVANT item, one block:
### <feature name> [ADOPT | TRIAL | WATCH | KEEP LOCAL]
- Source: <source, version or date>
- Touches: <named component(s) from the inventory>
- Gain: <what gets replaced or better, concretely>
- Local/no-AI check: <can our own deterministic/local tooling match it? say how>
- Cloud/cost: <new Anthropic dependency or data flow? cost?>
ADOPT = clear win, low risk. TRIAL = promising, test first. WATCH = beta/premature.
KEEP LOCAL = looks relevant but our local way is better (say why in one line).
After the blocks, one line: "Not relevant: <N> items." No list of them.
If nothing is relevant, output exactly: "Nothing relevant today."
"""


def judge(inventory: str, new: list[dict]) -> str | None:
    lines = [f"- [{e['src']} {e['section']}] {e['text']}" for e in new]
    prompt = f"{POLICY}\n\n=== INVENTORY ===\n{inventory}\n\n=== NEW RELEASE ENTRIES ({len(new)}) ===\n" + "\n".join(lines)
    try:
        r = subprocess.run(
            [CLAUDE_BIN, "-p", "--model", "sonnet", "--output-format", "text",
             "--strict-mcp-config", "--no-session-persistence",
             "--disallowedTools", "Bash Edit Write NotebookEdit WebFetch WebSearch Agent"],
            input=prompt, capture_output=True, text=True, timeout=900, cwd=str(STATE_DIR))
        out = r.stdout.strip()
        return out or None
    except Exception:
        return None


# ----------------------------------------------------------------------- post
def post(subject: str, body: str) -> str:
    data = json.dumps({"to": "host", "subject": subject, "body": body,
                       "discussion_type": "postmortem"}).encode()
    req = urllib.request.Request(f"{CHATROOM_URL}/api/threads", data=data, method="POST",
                                 headers={"Content-Type": "application/json",
                                          "X-PB-Chatroom-Participant": "host-auto"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            try:
                return json.loads(r.read()).get("id", "")
            except Exception:
                return ""
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"HTTP {e.code}: {e.read()[:300]!r} (subject {len(subject)}c, body {len(body)}c)") from None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-ai", action="store_true")
    ap.add_argument("--no-post", action="store_true", help="save state + report, skip chatroom (tests)")
    args = ap.parse_args()

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    sf = STATE_DIR / "state.json"
    st = json.loads(sf.read_text()) if sf.exists() else {}
    new, failed = [], []
    for src in SOURCES:
        text = fetch(src)
        if text is None:
            failed.append(src["name"])
            continue
        entries = parse(src, text)
        if not entries:
            failed.append(f"{src['name']} (parsed 0 entries: page format changed?)")
            continue
        for e in diff_source(src, entries, st):
            e["src"] = src["name"]
            new.append(e)

    inventory = build_inventory()
    if not args.dry_run:
        (STATE_DIR / "inventory.md").write_text(inventory)

    today = dt.date.today().isoformat()
    print(f"[{dt.datetime.now().isoformat(timespec='seconds')}] new entries: {len(new)}"
          + (f"; source failures: {', '.join(failed)}" if failed else ""))
    if not new:
        if not args.dry_run:
            sf.write_text(json.dumps(st))
        # A source that keeps failing is surfaced by the next real post / the log.
        return 0

    raw = "\n".join(f"- [{e['src']} {e['section']}] {e['text']}" for e in new)
    verdict = None if args.no_ai else judge(inventory, new)
    if args.dry_run and args.no_ai:
        print(raw)
        return 0

    n_rel = len(re.findall(r"^### ", verdict or "", re.M))
    subject = f"{SUBJECT_PREFIX} {today}: {n_rel} worth a look of {len(new)} new"
    report = STATE_DIR / "reports" / f"{today}.md"
    body = []
    shown = verdict if verdict else (
        "(AI review unavailable or skipped. Raw new entries are in the report below. Re-run: "
        "python3 ~/claude-skills-central/scripts/anthropic-feature-scout.py)")
    if len(shown) > BODY_BUDGET:
        # chatroom rejects bodies over 10,000 chars (HTTP 422): headings + one gain line each
        keep = []
        for blk in re.split(r"(?m)^(?=### )", shown):
            if not blk.startswith("### "):
                continue
            head = blk.splitlines()[0]
            gain = next((ln for ln in blk.splitlines() if ln.startswith("- Gain:")), "")
            keep.append(f"{head}\n{gain[:220]}")
        shown = "\n\n".join(keep)[:BODY_BUDGET] + "\n\n(Shortened for the chatroom. Full verdicts are in the report.)"
    body.append(shown)
    body.append(f"\nFull raw list: {report}")
    body.append("Open candidates from all days: ~/monitor/feature-scout/candidates.md")
    body.append("Park one: tell a session \"add <feature> to the research list\".")
    if failed:
        body.append(f"Source fetch/parse failures: {', '.join(failed)}")
    body_s = "\n".join(body)

    if args.dry_run:
        print(subject)
        print(body_s)
        print("\n--- raw ---\n" + raw)
        return 0

    report.parent.mkdir(exist_ok=True)
    report.write_text(f"# {subject}\n\n{verdict or ''}\n\n## Raw new entries\n{raw}\n")

    def save_candidates():
        if verdict and n_rel:
            with open(STATE_DIR / "candidates.md", "a") as f:
                f.write(f"\n\n## {today}\n\n{verdict}\n")

    if args.no_post:
        save_candidates()
        print(f"not posted (--no-post): {subject}")
        sf.write_text(json.dumps(st))
        return 0
    try:
        tid = post(subject, body_s)
        print(f"posted: {subject} {tid}")
        save_candidates()
        retire = CSC / "scripts/chatroom-retire-superseded.sh"
        if tid and retire.exists():
            subprocess.run([str(retire), SUBJECT_PREFIX, tid], timeout=60)
    except Exception as e:
        print(f"chatroom post failed: {e}")
        return 1  # state not saved -> same entries retried tomorrow
    sf.write_text(json.dumps(st))
    return 0


if __name__ == "__main__":
    sys.exit(main())
