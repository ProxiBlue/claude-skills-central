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
  - Bash: git add / commit / merge / cherry-pick / revert / rebase / am / rm / mv / reset /
    checkout / switch / restore / push / pull / apply / clean / worktree add, the plumbing that
    builds a commit by hand (commit-tree, update-index, read-tree, update-ref), git tag and
    git branch when they create, move or delete, and every git stash form but list/show.
    Target = cwd after `cd` / `pushd`, `git -C`, `--work-tree`,
    `--git-dir`, `GIT_DIR=` / `GIT_WORK_TREE=`. Also looks inside loop and `if` bodies, subshells,
    `$(...)` and backticks, heredocs that are shell code (`bash <<EOF`, or `cat > x.sh <<EOF`
    then `ddev exec bash x.sh`: a git write under /var/www/html is a write in a project), `bash -c` / `sh -c` / `eval`, xargs / find -exec / timeout and other
    wrappers, `ddev exec` and `docker exec ddev-<name>-web`.
  - The same git writes when the target cannot be resolved (host-tickets #32, 2026-12-25: one
    `for p in ...; do git -C $p commit` loop committed in 13 project repos, because the guard saw
    the literal `$p`). The guard reads the command, it never runs it. It follows what it can
    prove: `VAR=literal`, `for VAR in <literal words>`, `$HOME`, `$PWD`, `$(pwd)` and
    `$(git rev-parse --show-toplevel)`. Any other `$var`, `$(...)`, backtick, glob, `cd -` or
    xargs/find placeholder in the target fails closed. Reads are never blocked.
  - Agent: HCF plan agents (hcf:tdd-worker, hcf:standards-enforcer, hcf:devils-advocate, and the
    same names without the prefix) when cwd or the prompt points at a project. Any agent with
    isolation "worktree" when cwd is a project.
  - Skill: hcf:plan-orchestrate / hcf:plan-create when cwd or args point at a project.

Containers are never touched (/.dockerenv or IS_DDEV_PROJECT). No bypass and no per-project
opt-out: Lucas runs anything he wants done on the host in his own terminal.

Test overrides: HOST_TAKEOVER_GUARD_CONTAINER (1 = container, 0 = host),
HOST_TAKEOVER_GUARD_ROOTS (colon-separated search roots), HOST_TAKEOVER_GUARD_ALLOW_FILE.
Defensive: malformed hook input, missing fields or a git failure never block.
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

GIT_BLOCKED = {"add", "commit", "merge", "cherry-pick", "revert", "rebase", "am",
               "rm", "mv", "reset", "checkout", "switch", "restore", "push", "pull", "apply",
               "clean", "commit-tree", "update-index", "read-tree", "update-ref"}
GIT_DRY_RUN_OK = {"rm", "mv", "push", "clean"}  # read-only with -n / --dry-run
GIT_STASH_READONLY = {"list", "show"}
GIT_TAG_LIST = {"-l", "--list", "-v", "--verify", "--contains", "--no-contains", "--points-at",
                "--merged", "--no-merged", "--sort", "--format", "--column"}
GIT_TAG_WRITE = {"-d", "--delete", "-a", "--annotate", "-s", "--sign", "-m", "--message", "-F",
                 "--file", "-f", "--force", "-u", "--local-user", "-e", "--edit"}
GIT_BRANCH_LIST = {"-l", "--list", "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose",
                   "--show-current", "--contains", "--no-contains", "--merged", "--no-merged",
                   "--points-at", "--sort", "--format", "--column"}
GIT_BRANCH_WRITE = {"-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy", "-f",
                    "--force", "-u", "--set-upstream-to", "--unset-upstream", "--edit-description"}
GIT_WRITE_RE = (r"\bgit\b[^;&|]*\b(add|commit|merge|cherry-pick|revert|rebase|am|rm|mv|reset|"
                r"checkout|switch|restore|push|pull|apply|clean|commit-tree|update-index|read-tree|"
                r"update-ref)\b")
HCF_AGENTS = {"tdd-worker", "standards-enforcer", "devils-advocate"}
HCF_SKILLS = {"plan-orchestrate", "plan-create"}
PUNCT = set("();<>|&")
REDIRECT_RE = re.compile(r"^(<<?<?-?|>>?|>&|&>>?|<&|>\||<>)$")
KEYWORDS = {"do", "then", "else", "elif", "if", "while", "until", "{", "!", "time", "coproc"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
# Commands that run another command: the guard looks past them for the git / shell they start.
WRAPPERS = {"sudo", "doas", "command", "env", "time", "nohup", "nice", "exec", "builtin", "xargs",
            "find", "parallel", "timeout", "watch", "flock", "stdbuf", "ionice", "setsid", "chronic"}
DISPATCH = SHELLS | {"git", "eval", "ddev", "docker"}
DECLARE = {"export", "local", "declare", "typeset", "readonly"}
ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$", re.S)
NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
VAR_RE = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")
UNRESOLVED_RE = re.compile(r"[$`*?]|\{\}")     # a path the guard cannot prove
HEREDOC_RE = re.compile(r"<<-?[ \t]*(['\"]?)\\?([A-Za-z_][A-Za-z0-9_]*)\1")
SHELL_LINE_RE = re.compile(r"(^|[\s;|&(/])(bash|sh|zsh|dash|ksh|eval|source|ddev\s+ssh)\b")
REMOTE_LINE_RE = re.compile(r"(^|[\s;|&(/])(?<!ddev )ssh\s")
REDIRECT_TARGET_RE = re.compile(r"(?<![<&\d])>>?\s*([^\s;&|<>]+)|\btee\s+(?:-a\s+)?([^\s;&|<>]+)")
# A heredoc written to one of these is text or another language, never a shell script to run.
DATA_FILE_RE = re.compile(r"\.(md|txt|json|ya?ml|html?|css|js|ts|py|toml|csv|xml|ini|conf|cfg|log|env|"
                          r"sql|diff|patch|svg|rst|php|service|timer|desktop)$", re.I)
# Where a DDEV container mounts its project. On the host this path names "some project".
CONTAINER_ROOT = os.environ.get("HOST_TAKEOVER_GUARD_CONTAINER_ROOT") or "/var/www/html"
SAME_DIR_SUBST = {"pwd", "pwd -P", "pwd -L", "git rev-parse --show-toplevel"}
MAX_FANOUT = 64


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


class Hit(str):
    """Why a call is blocked. kind: 'project' (lands in a project) or 'unresolved' (cannot tell)."""
    kind = "project"


def unresolved_hit(text):
    hit = Hit(text)
    hit.kind = "unresolved"
    return hit


class Scope:
    """What the guard can prove about the shell at one point of the command: where it is and
    which variables hold a literal. Every entry is a list of possible values."""

    def __init__(self, cwds, variables=None):
        self.cwds = list(cwds)
        self.vars = dict(variables or {})
        self.dirstack = []

    def clone(self):
        other = Scope(self.cwds, self.vars)
        other.dirstack = list(self.dirstack)
        return other


def unresolved(path):
    return bool(UNRESOLVED_RE.search(path))


def capped(values):
    out = list(dict.fromkeys(values))
    return out if len(out) <= MAX_FANOUT else ["$too_many_to_follow"]


def ddev_root_above(path):
    """The nearest directory at or above `path` that holds a DDEV config, or None."""
    while path and path != os.path.dirname(path):
        if os.path.isfile(os.path.join(path, ".ddev", "config.yaml")):
            return path
        path = os.path.dirname(path)
    return None


def join(base, dest):
    dest = os.path.expanduser(dest)
    if (dest == CONTAINER_ROOT or dest.startswith(CONTAINER_ROOT + "/")) and not os.path.isdir(CONTAINER_ROOT):
        # A container path, as in a script written for `ddev exec`. Seen from a DDEV repo it is
        # that repo; from anywhere else it stays as it is and judge() reads it as a project.
        root = ddev_root_above(base) if base and not unresolved(base) else None
        if root:
            return root + dest[len(CONTAINER_ROOT):]
    return dest if os.path.isabs(dest) else os.path.join(base or "", dest)


def expand(token, scope):
    """Every value `token` can take, using only what the guard can prove. A variable it cannot
    prove stays in the text, so the result still reads as unresolved."""
    results = [token]
    for name in dict.fromkeys(m.group(1) or m.group(2) for m in VAR_RE.finditer(token)):
        if name in scope.vars:
            values = scope.vars[name]
        elif name == "HOME":
            values = [os.path.expanduser("~")]
        elif name == "PWD":
            values = scope.cwds
        else:
            continue
        pattern = re.compile(r"\$(?:\{%s\}|%s(?![A-Za-z0-9_]))" % (name, name))
        results = [pattern.sub(lambda _m, v=v: v, r) for r in results for v in values]
        if len(results) > MAX_FANOUT:
            return [token]
    return results


def heredoc_end(text, pos, word):
    """Index just past the heredoc body that starts on the line after `pos`, or -1."""
    nl = text.find("\n", pos)
    if nl < 0:
        return -1
    i = nl + 1
    while i <= len(text):
        end = text.find("\n", i)
        line = text[i:end if end >= 0 else len(text)]
        if line.strip() == word:
            return i + len(line)
        if end < 0:
            return -1
        i = end + 1
    return -1


def find_close(text, start):
    """text[start] is the '(' of a `$(`. Index of its ')' or -1. Skips quotes and heredoc bodies."""
    depth, i, quote = 0, start, None
    while i < len(text):
        c = text[i]
        if quote == "'":
            if c == "'":
                quote = None
        elif c == "\\":
            i += 1
        elif quote == '"':
            if c == '"':
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "<" and text.startswith("<<", i) and not text.startswith("<<<", i):
            m = HEREDOC_RE.match(text, i)
            end = heredoc_end(text, m.end(), m.group(2)) if m else -1
            if end > 0:
                i = end
                continue
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def heredoc_is_script(opening):
    """Does the line that opens a heredoc make its body shell code? Yes when it feeds a local
    shell (`bash <<EOF`, `ddev exec bash`, `ddev ssh`) or is written to a file that can be run
    (`cat > x.sh <<EOF`, then `ddev exec bash x.sh`: how commits reached project repos). No for
    a body sent over plain ssh, piped to another program, or written to a text / data file."""
    if REMOTE_LINE_RE.search(opening):
        return False
    if SHELL_LINE_RE.search(opening):
        return True
    targets = [a or b for a, b in REDIRECT_TARGET_RE.findall(opening.replace("<<", "  "))]
    return any(not DATA_FILE_RE.search(t.strip("'\"")) for t in targets if t != "/dev/null")


def prepare(command, subs):
    """Make the command readable for the tokenizer. Lifts `$(...)`, backticks and heredoc bodies
    that are shell code out into `subs`, each checked as a command of its own, and leaves a
    `${__CSn__}` variable behind. Drops heredoc bodies that are text, comment lines and line
    continuations. Raises ValueError when a substitution never closes."""
    text = re.sub(r"(?m)^[ \t]*#.*$", "", command.replace("\\\n", " "))
    out, i, quote, line_start = [], 0, None, 0
    while i < len(text):
        c = text[i]
        if quote == "'":
            out.append(c)
            if c == "'":
                quote = None
            i += 1
            continue
        if c == "\\" and i + 1 < len(text):
            out.append(text[i:i + 2])
            i += 2
            continue
        if c == "\n" and quote is None:
            line_start = i + 1
        if c == "'" and quote is None:
            quote = "'"
        elif c == '"':
            quote = None if quote == '"' else '"'
        elif c == "$" and text.startswith("$((", i):
            end = text.find("))", i)
            if end < 0:
                raise ValueError("arithmetic never closes")
            out.append("0")
            i = end + 2
            continue
        elif (c == "$" and text.startswith("$(", i)) or c == "`":
            if c == "`":
                end = text.find("`", i + 1)
                inner = text[i + 1:end]
            else:
                end = find_close(text, i + 1)
                inner = text[i + 2:end]
            if end < 0:
                raise ValueError("substitution never closes")
            if " ".join(inner.split()) in SAME_DIR_SUBST:
                out.append("${PWD}")        # same repo as the directory it runs in
            else:
                subs.append(inner)
                out.append("${__CS%d__}" % (len(subs) - 1))
            i = end + 1
            continue
        elif c == "<" and quote is None and text.startswith("<<", i) and not text.startswith("<<<", i):
            m = HEREDOC_RE.match(text, i)
            end = heredoc_end(text, m.end(), m.group(2)) if m else -1
            if end > 0:
                nl = text.find("\n", i)
                out.append(text[i:nl])
                if heredoc_is_script(text[line_start:nl]):
                    body = text[nl + 1:end]
                    subs.append(body[:body.rfind("\n") + 1])     # without the delimiter line
                    out.append("\n: ${__CS%d__}" % (len(subs) - 1))
                i = end
                continue
        out.append(c)
        i += 1
    return "".join(out)


def split_segments(text):
    """Yield (tokens, separator) for each simple command. The separator is the run of shell
    punctuation that ended it, so the caller can follow subshell parentheses."""
    lexer = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    segment = []
    for tok in lexer:
        if tok and set(tok) <= PUNCT and not REDIRECT_RE.match(tok):
            yield segment, tok
            segment = []
        else:
            segment.append(tok)
    yield segment, ""


def names_a_ref(rest, write_flags, list_flags):
    """True when `git tag` / `git branch` creates, moves or deletes, False when it only lists."""
    flags = [r.split("=", 1)[0] for r in rest if r.startswith("-")]
    if any(f in write_flags for f in flags):
        return True
    if any(f in list_flags or re.match(r"^-n\d*$", f) for f in flags):
        return False
    return any(not r.startswith("-") for r in rest)


def git_verdict(args, scope, env):
    """Return (blocked_description, possible_target_dirs) or (None, []) for a git argv after 'git'."""
    bases = list(scope.cwds)
    extra = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-C" and i + 1 < len(args):
            bases = capped(join(b, v) for b in bases for v in expand(args[i + 1], scope))
            i += 2
            continue
        if a in ("--git-dir", "--work-tree") and i + 1 < len(args):
            extra += [join(b, v) for b in bases for v in expand(args[i + 1], scope)]
            i += 2
            continue
        if a.startswith(("--git-dir=", "--work-tree=")):
            extra += [join(b, v) for b in bases for v in expand(a.split("=", 1)[1], scope)]
            i += 1
            continue
        if a in ("-c", "--namespace", "--config-env", "--exec-path", "--super-prefix") and i + 1 < len(args):
            i += 2
            continue
        if a.startswith("-"):
            i += 1
            continue
        break
    if i >= len(args):
        return None, []
    sub = args[i]
    rest = args[i + 1:]
    what = None
    if unresolved(sub):
        what = f"git {sub}"
    elif sub in GIT_BLOCKED:
        if not (sub in GIT_DRY_RUN_OK and any(r in ("-n", "--dry-run") for r in rest)):
            what = f"git {sub}"
    elif sub == "stash":
        action = next((r for r in rest if not r.startswith("-")), "push")
        if action not in GIT_STASH_READONLY:
            what = f"git stash {action}"
    elif sub == "worktree" and rest[:1] == ["add"]:
        what = "git worktree add"
    elif sub == "tag" and names_a_ref(rest, GIT_TAG_WRITE, GIT_TAG_LIST):
        what = "git tag"
    elif sub == "branch" and names_a_ref(rest, GIT_BRANCH_WRITE, GIT_BRANCH_LIST):
        what = "git branch"
    if not what:
        return None, []
    for values in env.values():
        extra += [join(b, v) for b in bases for v in values]
    return what, capped(bases + extra)


def judge(what, targets, projects):
    in_container_path = not os.path.isdir(CONTAINER_ROOT)
    for target in targets:
        if not unresolved(target):
            root = project_for_path(target, projects)
            if root:
                return Hit(f"{what} in {root}")
        if in_container_path and (target == CONTAINER_ROOT or target.startswith(CONTAINER_ROOT + "/")):
            return Hit(f"{what} in a DDEV container path ({target}): that is a project's repo")
    for target in targets:
        if unresolved(target):
            known = target[:UNRESOLVED_RE.search(target).start()].rpartition("/")[0]
            root = project_for_path(known, projects) if known else None
            if root:                                # .../project/worktrees/$name: still that project
                return Hit(f"{what} in {root}")
            return unresolved_hit(f"{what}, target not resolvable: {target}")
    return None


def run_inner(command, scope, projects, depth, ctx):
    return check_command(command, scope.clone(), projects, depth + 1, ctx)


def dispatch(tokens, assignments, scope, projects, depth, ctx):
    """Judge one simple command (argv `tokens`, with its `NAME=value` prefix)."""
    hops = 0
    while tokens and os.path.basename(tokens[0]) in WRAPPERS and hops < 4:
        wrapper = os.path.basename(tokens[0])
        nxt = next((k for k, t in enumerate(tokens[1:], 1) if os.path.basename(t) in DISPATCH), None)
        if nxt is None:
            return None
        if wrapper == "find" and any(t in ("-execdir", "-okdir") for t in tokens[:nxt]):
            scope = scope.clone()
            scope.cwds = ["{}"]                      # runs in each directory find matches
        assignments = assignments + [m for m in map(ASSIGN_RE.match, tokens[1:nxt]) if m]
        tokens = tokens[nxt:]
        hops += 1
    if not tokens:
        return None
    head = os.path.basename(tokens[0])
    if head in SHELLS and "-c" in tokens:
        idx = tokens.index("-c")
        return run_inner(tokens[idx + 1], scope, projects, depth, ctx) if idx + 1 < len(tokens) else None
    if head == "eval":
        return run_inner(" ".join(tokens[1:]), scope, projects, depth, ctx)
    if head == "ddev" and len(tokens) > 2 and tokens[1] == "exec":
        inner = list(tokens[2:])
        while inner and inner[0].startswith("-"):
            opt = inner.pop(0)
            if opt in ("-s", "--service", "-d", "--dir") and inner:
                inner.pop(0)
        if not inner:
            return None
        roots = [r for r in (project_for_path(c, projects) for c in scope.cwds if not unresolved(c)) if r]
        where = roots[:1] or [c for c in scope.cwds if unresolved(c)][:1]
        if where:                                   # in a project, or in a place the guard cannot tell
            return check_command(shlex.join(inner), Scope(where, scope.vars), projects, depth + 1, ctx)
        return None
    if head == "docker" and len(tokens) > 2 and tokens[1] == "exec":
        names = {f"ddev-{name}-web": root for root, name in projects.items()}
        for j, tok in enumerate(tokens[2:], start=2):
            where = names.get(tok) or (tok if tok.startswith("ddev-") and unresolved(tok) else None)
            if where:
                return check_command(shlex.join(tokens[j + 1:]), Scope([where], scope.vars), projects, depth + 1, ctx)
        return None
    if head == "git":
        env = {}
        for name in ("GIT_DIR", "GIT_WORK_TREE"):
            given = [m.group(3) for m in assignments if m.group(1) == name]
            if given:
                env[name] = expand(given[-1], scope)
            elif name in scope.vars:
                env[name] = scope.vars[name]
        what, targets = git_verdict(tokens[1:], scope, env)
        if what:
            return judge(what, targets, projects)
    return None


def remember(match, scope):
    name, appended, value = match.group(1), match.group(2), match.group(3)
    scope.vars[name] = ["$" + name] if appended else capped(expand(value, scope))


def check_segment(tokens, scope, projects, depth, ctx):
    for tok in tokens:                              # commands lifted out of $(...) and backticks
        for num in re.findall(r"__CS(\d+)__", tok):
            if int(num) < len(ctx["subs"]) and num not in ctx["done"]:
                ctx["done"].add(num)
                hit = run_inner(ctx["subs"][int(num)], scope, projects, depth, ctx)
                if hit:
                    return hit
    while tokens and tokens[0] in KEYWORDS:
        tokens = tokens[1:]
    if not tokens:
        return None
    if tokens[0] in ("for", "select") and len(tokens) > 1:
        name = tokens[1]
        if len(tokens) > 3 and tokens[2] == "in":
            scope.vars[name] = capped(v for word in tokens[3:] for v in expand(word, scope))
        else:
            scope.vars[name] = ["$" + name]
        return None
    assignments = []
    while tokens and ASSIGN_RE.match(tokens[0]):
        assignments.append(ASSIGN_RE.match(tokens[0]))
        tokens = tokens[1:]
    if not tokens:                                  # a plain `NAME=value`: it stays set
        for m in assignments:
            remember(m, scope)
        return None
    head = os.path.basename(tokens[0])
    if head in DECLARE:
        for m in filter(None, map(ASSIGN_RE.match, tokens[1:])):
            remember(m, scope)
        return None
    if head in ("read", "mapfile", "readarray", "unset", "getopts"):
        for tok in tokens[1:]:
            if NAME_RE.match(tok):
                scope.vars[tok] = ["$" + tok]       # value comes from input: not provable
        return None
    if head in ("cd", "pushd"):
        args = [t for t in tokens[1:] if t == "-" or not t.startswith(("-", "+"))]
        if head == "pushd":
            scope.dirstack.append(list(scope.cwds))
        if not args:
            dests = ["~"] if head == "cd" else ["$OLDPWD"]
        elif args[0] == "-":
            dests = ["$OLDPWD"]
        else:
            dests = expand(args[0], scope)
        scope.cwds = capped(join(c, d) for c in scope.cwds for d in dests)
        return None
    if head == "popd":
        scope.cwds = scope.dirstack.pop() if scope.dirstack else ["$OLDPWD"]
        return None
    return dispatch(tokens, assignments, scope, projects, depth, ctx)


def fallback(command, scope, projects):
    """The text would not tokenize (unbalanced quote). Judge it on its words alone."""
    if not re.search(GIT_WRITE_RE, command):
        return None
    if CONTAINER_ROOT in command and not os.path.isdir(CONTAINER_ROOT):
        return Hit(f"git write command (unparsed) in a DDEV container path ({CONTAINER_ROOT})")
    for cwd in scope.cwds:
        root = None if unresolved(cwd) else project_for_path(cwd, projects)
        if root:
            return Hit(f"git write command (unparsed) in {root}")
    root = project_in_text(command, projects)
    if root:
        return Hit(f"git write command (unparsed) in {root}")
    if any(unresolved(c) for c in scope.cwds) or re.search(
            r"(-C|--git-dir|--work-tree|\bcd|\bpushd|\bGIT_DIR|\bGIT_WORK_TREE)[=\s]+[\"']?[^\s;&|]*[$`]", command):
        return unresolved_hit("git write command (unparsed), target not resolvable")
    return None


def walk(segments, scope, projects, depth, ctx, saved):
    for tokens, sep in segments:
        hit = check_segment(tokens, scope, projects, depth, ctx)
        if hit:
            return hit
        for ch in sep:                              # a subshell keeps its cd and variables to itself
            if ch == "(":
                saved.append((list(scope.cwds), dict(scope.vars), list(scope.dirstack)))
            elif ch == ")" and saved:
                scope.cwds, scope.vars, scope.dirstack = saved.pop()
    return None


def check_command(command, scope, projects, depth=0, ctx=None):
    if depth > 6 or not command:
        return None
    if isinstance(scope, str):
        scope = Scope([scope])
    ctx = ctx if ctx is not None else {"subs": [], "done": set()}
    saved = []
    try:
        text = prepare(command, ctx["subs"])
    except ValueError:
        text = None
    if text is not None:
        try:
            return walk(list(split_segments(text)), scope, projects, depth, ctx, saved)
        except ValueError:
            pass
    # A quote never closes somewhere. Read it line by line, so one bad line does not hide the
    # rest: lines that tokenize are judged as usual, the others on their words.
    lines = (text if text is not None else command).split("\n")
    if len(lines) == 1:
        return fallback(command, scope, projects)
    for line in lines:
        try:
            segments = list(split_segments(line if text is not None else prepare(line, ctx["subs"])))
        except ValueError:
            hit = fallback(line, scope, projects)
        else:
            hit = walk(segments, scope, projects, depth, ctx, saved)
        if hit:
            return hit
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


def block_unresolved(what):
    sys.stderr.write(
        f"BLOCKED by host-takeover-guard: {what}\n\n"
        "The guard reads the command, it does not run it. This git write lands in a repo the\n"
        "guard cannot work out: the path comes from a shell variable it cannot follow, a\n"
        "command substitution, a glob, `cd -`, or an xargs/find placeholder. It is refused,\n"
        "because that is how 13 project repos got host commits (host-tickets #32).\n\n"
        "Target is a host-owned or plain repo: run it again with the literal path in the\n"
        "command (`git -C /abs/path ...`, or `for r in /abs/a /abs/b; do git -C $r ...; done`).\n"
        "Reads (status, log, diff, ls-files) are never blocked.\n"
        "Target is a project repo: a host session does not stage, commit, reset, switch or push\n"
        "there. Hand the work to that project's container session (ListAgents -> SendMessage\n"
        "with [handover]); no live session -> chatroom thread to it. Do not edit this hook or\n"
        "its allow file.\n"
    )
    sys.exit(2)


def block(what):
    if getattr(what, "kind", "project") == "unresolved":
        block_unresolved(what)
    sys.stderr.write(
        f"BLOCKED by host-takeover-guard: {what}\n\n"
        "Host agents assist, they never take over a project's work (Lucas 2026-12-02).\n"
        "A host session may: run host-only ops, answer what a project session asks, make the\n"
        "security call on a request and then action the ones it approves.\n"
        "A host session may NOT: stage, commit, reset, restore, switch branch, tag or push in a\n"
        "project repo or worktree, create project worktrees, run HCF plan-create /\n"
        "plan-orchestrate or HCF workers for a project, or take over a handover.\n\n"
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
