#!/usr/bin/env python3
"""PreToolUse hook (host only): a host agent assists, it never takes over a project's work.

Lucas 2026-12-02: "a host agent cannot take over work, it can assist, and make security
judgement calls on the requests asked. and then action them"

Trigger: 2026-12-01, host-workspace-2 took over pdftovec task 016 (embroidery stitch types) and
ran a tdd-worker from the host inside the project worktree.

A project repo is any repo whose root has a DDEV Claude launcher (.ddev/commands/web/claude), so
it has its own container session to do the work. Roots listed in host-takeover-guard.allow are
host-owned (billing = the website, fleet templates) and stay out of scope. Worktrees count as their
main repo, wherever they live (resolved through git's common dir).

Blocks, when the target is a project repo:
  - Bash: git add / commit / merge / cherry-pick / revert / rebase / am / worktree add, and any
    git stash except list/show. Target = cwd, after `cd`, `git -C`, `--work-tree`. Also looks
    inside `bash -c` / `sh -c` / `eval`, `ddev exec` and `docker exec ddev-<name>-web`.
  - Agent: HCF plan agents (hcf:tdd-worker, hcf:standards-enforcer, hcf:devils-advocate, and the
    same names without the prefix) when cwd or the prompt points at a project. Any agent with
    isolation "worktree" when cwd is a project.
  - Skill: hcf:plan-orchestrate / hcf:plan-create when cwd or args point at a project.

Containers are never touched (/.dockerenv or IS_DDEV_PROJECT). No bypass and no per-project
opt-out: Lucas runs anything he wants done on the host in his own terminal.

Test overrides: HOST_TAKEOVER_GUARD_CONTAINER (1 = container, 0 = host),
HOST_TAKEOVER_GUARD_ROOTS (colon-separated search roots), HOST_TAKEOVER_GUARD_ALLOW_FILE.
Defensive: unparseable input, missing fields or a git failure never block.
"""
import glob
import json
import os
import re
import shlex
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_ROOTS = ["/home/lucas/workspace", "/home/large/workspace_extra"]
MARKER = os.path.join(".ddev", "commands", "web", "claude")
SEARCH_DEPTH = 3

GIT_BLOCKED = {"add", "commit", "merge", "cherry-pick", "revert", "rebase", "am"}
GIT_STASH_READONLY = {"list", "show"}
HCF_AGENTS = {"tdd-worker", "standards-enforcer", "devils-advocate"}
HCF_SKILLS = {"plan-orchestrate", "plan-create"}
SEPARATORS = {";", "&&", "||", "|", "&", "|&", "(", ")", ";;"}
PREFIX_WORDS = {"sudo", "command", "env", "time", "nohup", "nice", "exec", "builtin"}


def in_container():
    forced = os.environ.get("HOST_TAKEOVER_GUARD_CONTAINER")
    if forced is not None:
        return forced == "1"
    return os.path.exists("/.dockerenv") or bool(os.environ.get("IS_DDEV_PROJECT"))


def real(path):
    try:
        return os.path.realpath(os.path.expanduser(path))
    except (OSError, ValueError):
        return path


def load_allow():
    path = os.environ.get("HOST_TAKEOVER_GUARD_ALLOW_FILE") or os.path.join(HERE, "host-takeover-guard.allow")
    allowed = set()
    try:
        with open(path) as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip()
                if line:
                    allowed.add(real(line))
    except OSError:
        pass
    return allowed


def ddev_name(root):
    try:
        with open(os.path.join(root, ".ddev", "config.yaml")) as fh:
            for line in fh:
                m = re.match(r"^name:\s*['\"]?([A-Za-z0-9_.-]+)", line)
                if m:
                    return m.group(1)
    except OSError:
        pass
    return os.path.basename(root)


def discover_projects():
    roots_env = os.environ.get("HOST_TAKEOVER_GUARD_ROOTS")
    search = [r for r in (roots_env.split(":") if roots_env else DEFAULT_ROOTS) if r]
    allowed = load_allow()
    projects = {}
    for base in search:
        for depth in range(1, SEARCH_DEPTH + 1):
            pattern = os.path.join(base, *(["*"] * depth), MARKER)
            for hit in glob.glob(pattern):
                root = real(hit[: -len(MARKER) - 1])
                if root not in allowed:
                    projects[root] = ddev_name(root)
    return projects


def project_for_path(path, projects):
    if not path:
        return None
    p = real(path)
    for root in projects:
        if p == root or p.startswith(root + os.sep):
            return root
    probe = p
    while probe and not os.path.isdir(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            return None
        probe = parent
    try:
        out = subprocess.run(
            ["git", "-C", probe, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True, text=True, timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0:
        return None
    common = real(out.stdout.strip())
    main_root = os.path.dirname(common) if os.path.basename(common) == ".git" else common
    for root in projects:
        if main_root == root or main_root.startswith(root + os.sep):
            return root
    return None


def project_in_text(text, projects):
    if not text:
        return None
    for root in sorted(projects, key=len, reverse=True):
        if root in text:
            return root
    return None


def split_segments(command):
    lexer = shlex.shlex(command.replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    segment = []
    for tok in lexer:
        if tok in SEPARATORS:
            if segment:
                yield segment
            segment = []
        else:
            segment.append(tok)
    if segment:
        yield segment


def strip_prefix(tokens):
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok) or tok in PREFIX_WORDS:
            i += 1
            continue
        break
    return tokens[i:]


def git_verdict(args, cwd):
    """Return (blocked_description, target_dir) or (None, None) for a git argv after 'git'."""
    target = cwd
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-C" and i + 1 < len(args):
            nxt = args[i + 1]
            target = nxt if os.path.isabs(os.path.expanduser(nxt)) else os.path.join(target or "", nxt)
            i += 2
            continue
        if a in ("-c", "--git-dir", "--work-tree", "--namespace") and i + 1 < len(args):
            if a == "--work-tree":
                target = args[i + 1]
            i += 2
            continue
        if a.startswith("--work-tree="):
            target = a.split("=", 1)[1]
            i += 1
            continue
        if a.startswith("-"):
            i += 1
            continue
        break
    if i >= len(args):
        return None, None
    sub = args[i]
    rest = args[i + 1:]
    if sub in GIT_BLOCKED:
        return f"git {sub}", target
    if sub == "stash":
        action = next((r for r in rest if not r.startswith("-")), "push")
        if action not in GIT_STASH_READONLY:
            return f"git stash {action}", target
    if sub == "worktree" and rest[:1] == ["add"]:
        return "git worktree add", target
    return None, None


def check_command(command, cwd, projects, depth=0):
    if depth > 3 or not command:
        return None
    try:
        segments = list(split_segments(command))
    except ValueError:
        if re.search(r"\bgit\b[^;&|]*\b(add|commit|merge|cherry-pick|revert|rebase|am)\b", command):
            root = project_for_path(cwd, projects) or project_in_text(command, projects)
            if root:
                return f"git write command (unparsed) in {root}"
        return None
    for seg in segments:
        tokens = strip_prefix(seg)
        if not tokens:
            continue
        head = os.path.basename(tokens[0])
        if head in ("cd", "pushd"):
            dest = tokens[1] if len(tokens) > 1 else "~"
            dest = os.path.expanduser(dest)
            cwd = dest if os.path.isabs(dest) else os.path.join(cwd or "", dest)
            continue
        if head in ("bash", "sh", "zsh", "dash") and "-c" in tokens:
            idx = tokens.index("-c")
            if idx + 1 < len(tokens):
                hit = check_command(tokens[idx + 1], cwd, projects, depth + 1)
                if hit:
                    return hit
            continue
        if head == "eval":
            hit = check_command(" ".join(tokens[1:]), cwd, projects, depth + 1)
            if hit:
                return hit
            continue
        if head == "ddev" and len(tokens) > 2 and tokens[1] == "exec":
            root = project_for_path(cwd, projects)
            inner = list(tokens[2:])
            while inner and inner[0].startswith("-"):
                opt = inner.pop(0)
                if opt in ("-s", "--service", "-d", "--dir") and inner:
                    inner.pop(0)
            if root and inner:
                hit = check_command(shlex.join(inner), root, projects, depth + 1)
                if hit:
                    return hit
            continue
        if head == "docker" and len(tokens) > 2 and tokens[1] == "exec":
            names = {f"ddev-{name}-web": root for root, name in projects.items()}
            for j, tok in enumerate(tokens[2:], start=2):
                if tok in names:
                    inner = tokens[j + 1:]
                    hit = check_command(shlex.join(inner), names[tok], projects, depth + 1)
                    if hit:
                        return hit
                    break
            continue
        if head == "git":
            what, target = git_verdict(tokens[1:], cwd)
            if what:
                root = project_for_path(target, projects)
                if root:
                    return f"{what} in {root}"
    return None


def check_agent(tool_input, cwd, projects):
    sub = (tool_input.get("subagent_type") or "").strip()
    bare = sub.split(":", 1)[1] if ":" in sub else sub
    cwd_root = project_for_path(cwd, projects)
    if tool_input.get("isolation") == "worktree" and cwd_root:
        return f"agent worktree in {cwd_root}"
    if sub.startswith("hcf:") or bare in HCF_AGENTS:
        root = cwd_root or project_in_text(tool_input.get("prompt", ""), projects)
        if root:
            return f"{sub} agent for {root}"
    return None


def check_skill(tool_input, cwd, projects):
    skill = (tool_input.get("skill") or "").strip().lstrip("/")
    bare = skill.split(":", 1)[1] if ":" in skill else skill
    if bare not in HCF_SKILLS or (":" in skill and not skill.startswith("hcf:")):
        return None
    root = project_for_path(cwd, projects) or project_in_text(tool_input.get("args", ""), projects)
    if root:
        return f"{skill} for {root}"
    return None


def block(what):
    sys.stderr.write(
        f"BLOCKED by host-takeover-guard: {what}\n\n"
        "Host agents assist, they never take over a project's work (Lucas 2026-12-02).\n"
        "A host session may: run host-only ops, answer what a project session asks, make the\n"
        "security call on a request and then action the ones it approves.\n"
        "A host session may NOT: commit or stage in a project repo or worktree, create project\n"
        "worktrees, run HCF plan-create / plan-orchestrate or HCF workers for a project, or take\n"
        "over a handover.\n\n"
        "STOP. Do not retry, rephrase, wrap or delegate this (no bash -c, eval, sub-agent,\n"
        "workflow or peer request). Do not edit this hook or its allow file.\n"
        "Next step: hand the work to that project's container session (ListAgents ->\n"
        "SendMessage with [handover], state + next step + file paths). If no project session is\n"
        "live, open a chatroom thread to it. If Lucas wants it done on the host, he runs it in\n"
        "his own terminal.\n"
    )
    sys.exit(2)


def main():
    if in_container():
        return
    try:
        data = json.load(sys.stdin)
    except (ValueError, OSError):
        return
    tool = data.get("tool_name") or ""
    tool_input = data.get("tool_input") or {}
    cwd = data.get("cwd") or os.getcwd()
    if tool not in ("Bash", "Agent", "Task", "Skill"):
        return
    if tool == "Bash":
        command = tool_input.get("command") or ""
        if "git" not in command:
            return
        projects = discover_projects()
        hit = check_command(command, cwd, projects) if projects else None
    else:
        projects = discover_projects()
        if not projects:
            return
        hit = check_skill(tool_input, cwd, projects) if tool == "Skill" else check_agent(tool_input, cwd, projects)
    if hit:
        block(hit)


if __name__ == "__main__":
    main()
