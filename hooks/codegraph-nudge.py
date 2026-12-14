#!/usr/bin/env python3
"""PreToolUse hook (Bash | Grep | mcp__pb-codegraph__*): nudge a code search toward pb-codegraph.

Fires when an agent greps Magento code for something that looks like a code symbol (class, FQCN,
method, Class::method, event_name). Grep cannot see Magento's XML wiring (di.xml plugins and
preferences, events.xml observers, layout), so "grep found no callers" is not "no callers". The
codegraph-default rule says "graph first" but only auto-loads on a path trigger, and agents rarely
follow it: over 30 days of pps + lcd transcripts (measured 2026-12-03) there were ~1,230 recursive
greps over app/code / vendor / app/design against ~200 pb-codegraph calls, and 85 of 96
search-heavy sessions never queried the graph.

Idea from Graphify (github.com/Graphify-Labs/graphify, Apache-2.0): a soft PreToolUse nudge,
capped per session and silenced after a recent graph query. The code here is our own.

Never blocks. Adds additionalContext only, when ALL hold:
  - <repo>/.ddev/pb-codegraph/registry.json exists (project wired for pb-codegraph);
  - Bash: a segment starts with `grep -r…` / `rg` / `git grep`, aimed at app/code, app/design,
    vendor or the repo root. Grep tool: its path is one of those (or unset = repo root);
  - the search is not limited to templates/JS/CSS (--include / --glob / -t);
  - every alternative in the pattern looks like a symbol. Text searches (spaces, regex) pass.
At most 3 nudges per session; none for 30 min after any mcp__pb-codegraph__* call (this hook also
runs on those calls, to record them).

Opt-out: `codegraph-nudge` on its own line in <repo>/.claude/rules-disable. Silent on any error.
Test: bash codegraph-nudge.test.sh
"""
import json
import os
import re
import shlex
import sys
import time

CAP = 3
QUIET_SECS = 1800
STATE_DIR = os.environ.get("CODEGRAPH_NUDGE_STATE", os.path.join(os.environ.get("TMPDIR", "/tmp"), "codegraph-nudge"))

TREE = re.compile(r"(^|/)(app/code|app/design|vendor)(/|$)")
NON_PHP_GLOB = re.compile(r"\.(phtml|js|ts|html|less|css|scss|json|md|csv)\W*$", re.I)
NON_PHP_TYPES = {"js", "ts", "html", "css", "less", "json", "md", "markdown", "csv"}

FQCN = re.compile(r"[A-Za-z_]\w*(?:\\[A-Za-z_]\w*)+")
CLASS_METHOD = re.compile(r"[A-Z]\w*::\w+")
CLASS = re.compile(r"[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]*)+")          # ScraperRunner, FinalizeToken
METHOD = re.compile(r"[a-z][a-z0-9]*(?:[A-Z][a-z0-9]*)+")          # getJsData, afterPlaceOrder
EVENT = re.compile(r"[a-z][a-z0-9]*(?:_[a-z0-9]+){2,}")            # catalog_product_save_after

# Options that take a separate value, per tool (the value is never the pattern or a path).
GREP_ARGOPTS = {"-A", "-B", "-C", "-m", "-d", "-D", "-f", "--include", "--exclude", "--exclude-dir",
                "--max-count", "--context", "--after-context", "--before-context", "--file", "--label"}
RG_ARGOPTS = {"-A", "-B", "-C", "-m", "-M", "-g", "-t", "-T", "-j", "-d", "-f", "--glob", "--iglob",
              "--type", "--type-not", "--max-count", "--max-depth", "--context", "--after-context",
              "--before-context", "--threads", "--max-columns", "--file", "--pre", "--sort", "--sortr"}
SEPARATORS = {"&&", "||", ";", "|", "&", "|&", ";;"}


def opted_out(root):
    try:
        with open(os.path.join(root, ".claude", "rules-disable")) as f:
            return any(line.strip() == "codegraph-nudge" for line in f)
    except OSError:
        return False


def find_root(cwd):
    d = os.path.abspath(cwd or ".")
    while True:
        if os.path.isfile(os.path.join(d, ".ddev", "pb-codegraph", "registry.json")):
            return d
        parent = os.path.dirname(d)
        if parent == d:
            return None
        d = parent


def is_code_path(p, root, cwd):
    if p in ("", "*") or (p in (".", "./") and os.path.normpath(cwd) == os.path.normpath(root)):
        return True
    ap = os.path.normpath(p if os.path.isabs(p) else os.path.join(cwd, p))
    if ap == os.path.normpath(root):
        return True
    rel = os.path.relpath(ap, root) if ap.startswith(os.path.normpath(root) + os.sep) else p
    return bool(TREE.search(rel.replace(os.sep, "/")))


def segments(cmd):
    for line in cmd.splitlines():
        try:
            lex = shlex.shlex(line, posix=True, punctuation_chars=True)
            lex.whitespace_split = True
            toks = list(lex)
        except ValueError:
            continue
        seg, skip_next = [], False
        for t in toks:
            if skip_next:
                skip_next = False
                continue
            if t in SEPARATORS:
                if seg:
                    yield seg
                seg = []
            elif t and set(t) <= set("<>&"):            # redirection: drop it and its target
                if seg and seg[-1].isdigit():
                    seg.pop()
                skip_next = not t.endswith("&")
            elif t in ("(", ")"):
                continue
            else:
                seg.append(t)
        if seg:
            yield seg


def parse_search(seg):
    """Return (tool, patterns, paths, globs) for a recursive grep / rg / git grep segment, else None."""
    while seg and re.fullmatch(r"[A-Za-z_]\w*=.*", seg[0]):     # FOO=bar grep ...
        seg = seg[1:]
    if not seg:
        return None
    head = os.path.basename(seg[0])
    if head in ("grep", "egrep") and any(re.fullmatch(r"-[A-Za-z]*[rR][A-Za-z]*", t) or t == "--recursive" for t in seg[1:]):
        tool, rest, argopts = "grep", seg[1:], GREP_ARGOPTS
    elif head == "rg":
        tool, rest, argopts = "rg", seg[1:], RG_ARGOPTS
    elif head == "git" and len(seg) > 1 and seg[1] == "grep":
        tool, rest, argopts = "git grep", seg[2:], GREP_ARGOPTS
    else:
        return None
    patterns, positional, globs = [], [], []
    i, opts_done = 0, False
    while i < len(rest):
        t = rest[i]
        if not opts_done and t == "--":
            opts_done = True
        elif not opts_done and t in ("-e", "--regexp"):
            if i + 1 < len(rest):
                patterns.append(rest[i + 1])
            i += 1
        elif not opts_done and t.startswith("--regexp="):
            patterns.append(t.split("=", 1)[1])
        elif not opts_done and t in argopts:
            if t in ("--include", "-g", "--glob", "--iglob") and i + 1 < len(rest):
                globs.append(rest[i + 1])
            if t in ("-t", "--type") and i + 1 < len(rest):
                globs.append("type:" + rest[i + 1])
            i += 1
        elif not opts_done and t.startswith("-") and len(t) > 1:
            if t.startswith(("--include=", "--glob=", "--iglob=")):
                globs.append(t.split("=", 1)[1])
            elif t.startswith("--type="):
                globs.append("type:" + t.split("=", 1)[1])
        else:
            positional.append(t)
        i += 1
    if not patterns:
        if not positional:
            return None
        patterns, positional = [positional[0]], positional[1:]
    return tool, patterns, positional, globs


def templates_only(globs):
    if not globs:
        return False
    for g in globs:
        if g.startswith("type:"):
            if g[5:] not in NON_PHP_TYPES:
                return False
        elif g.startswith("!") or not NON_PHP_GLOB.search(g):
            return False
    return True


def classify(alt):
    a = alt.strip()
    a = re.sub(r"\\[bB<>]", "", a).strip("^$ ")
    a = re.sub(r"^(class|interface|trait|function|new|extends|implements|const)\s+", "", a)
    a = re.sub(r"(\\?\()+$", "", a)
    a = a.replace("\\\\", "\\")
    if a.startswith("->"):
        a = a[2:]
    a = a.lstrip("\\")
    if len(a) < 4 or " " in a:
        return None
    for kind, rx in (("fqcn", FQCN), ("class_method", CLASS_METHOD), ("class", CLASS),
                     ("method", METHOD), ("event", EVENT)):
        if rx.fullmatch(a):
            return kind, a
    return None


def symbols_in(pattern):
    alts = re.split(r"\\\||\|", pattern)
    out = []
    for alt in alts:
        c = classify(alt)
        if not c:
            return []
        out.append(c)
    return out


def message(syms, how):
    kind, name = syms[0]
    names = ", ".join(f"`{n}`" for _, n in syms[:3])
    if kind == "event":
        # snake_case is often an event, but can be a layout handle, cron job or column: find_symbol
        # covers the minted event/route/template nodes, observers_of_event the event case.
        call = (f'mcp__pb-codegraph__find_symbol {{"name":"{name}"}}; if it is an event, '
                f'mcp__pb-codegraph__query {{"template":"observers_of_event","params":{{"event":"{name}"}}}}')
    elif kind in ("method", "class_method"):
        call = (f'mcp__pb-codegraph__context {{"symbol":"{name}"}} or '
                f'mcp__pb-codegraph__query {{"template":"callers_of","params":{{"symbol":"{name}"}}}}')
    else:
        call = (f'mcp__pb-codegraph__find_symbol {{"name":"{name}"}}, then '
                f'mcp__pb-codegraph__impact {{"symbol":"{name}"}} for the blast radius')
    return (
        f"codegraph-nudge: {how} for {names}, which looks like a code symbol. Grep cannot see Magento "
        f"wiring (di.xml plugins/preferences, events.xml observers, layout), so no hit is not proof of no "
        f"caller. The graph answer: {call}. If those tools are deferred, load them with ToolSearch "
        f'"select:mcp__pb-codegraph__find_symbol,mcp__pb-codegraph__impact,mcp__pb-codegraph__context,'
        f'mcp__pb-codegraph__query". Grep stays right for literal text, config values and templates. '
        f"(Soft nudge, max {CAP} a session, quiet {QUIET_SECS // 60} min after any pb-codegraph call.)"
    )


def state_paths(session):
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", session or "nosession")[:80]
    return os.path.join(STATE_DIR, safe + ".count"), os.path.join(STATE_DIR, safe + ".oriented")


def main():
    data = json.load(sys.stdin)
    tool = data.get("tool_name", "")
    tin = data.get("tool_input") or {}
    cwd = data.get("cwd") or os.getcwd()
    root = find_root(cwd)
    if not root or opted_out(root):
        return
    count_f, oriented_f = state_paths(data.get("session_id", ""))

    if tool.startswith("mcp__pb-codegraph__"):
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(oriented_f, "w") as f:
            f.write(str(time.time()))
        return

    found = None
    if tool == "Grep":
        if not is_code_path(tin.get("path") or "", root, cwd):
            return
        globs = [g for g in [tin.get("glob")] if g] + (["type:" + tin["type"]] if tin.get("type") else [])
        if templates_only(globs):
            return
        syms = symbols_in(tin.get("pattern") or "")
        if syms:
            found = (syms, "Grep tool search")
    elif tool == "Bash":
        for seg in segments(tin.get("command") or ""):
            parsed = parse_search(seg)
            if not parsed:
                continue
            stool, patterns, paths, globs = parsed
            if stool == "grep" and not paths:
                continue                       # grep -r with no path reads stdin / cwd: too ambiguous
            if not all(is_code_path(p, root, cwd) for p in (paths or ["."])):
                continue
            if templates_only(globs):
                continue
            syms = [s for p in patterns for s in symbols_in(p)]
            if syms and all(symbols_in(p) for p in patterns):
                found = (syms, f"`{stool}` search")
                break
    if not found:
        return

    try:
        if time.time() - os.path.getmtime(oriented_f) < QUIET_SECS:
            return
    except OSError:
        pass
    try:
        with open(count_f) as f:
            n = int(f.read().strip() or 0)
    except (OSError, ValueError):
        n = 0
    if n >= CAP:
        return
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(count_f, "w") as f:
        f.write(str(n + 1))
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                             "additionalContext": message(*found)}}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
