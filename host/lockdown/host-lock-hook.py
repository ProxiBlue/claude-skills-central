#!/usr/bin/python3 -I
"""host-lock-hook: PreToolUse guard for every HOST Claude session. Installed root-owned at
/etc/claude-code/hooks/host-lock-hook.py and registered by /etc/claude-code/managed-settings.json
(matcher "*"), so no session can edit or unregister it.

Lucas 2026-11-27:
  "restrict this claude into workspace. it cannot access anything outside this folder, only children"
  "prevent any claude session on host that is not in ~/workspace, without explicit permission"
  "i am simply concerned the host AI access and does things not wanted, like wiping all my documents"
  "lets not sandbox" / "we don't want it to stop and ask" (test automation, docker, ddev)
  Project isolation is not wanted: AIs may read each other's projects and message each other.

"~/workspace" below means the zone: ~/workspace, /home/large/workspace_extra and the fleet
environment repos (ENV_REPOS: claude-skills-central, claude-plugins-central, claude-code-*-agents).

No sandbox: Bash runs with full access, so this hook is the guard against unwanted changes.
  deny  never (secrets, the lock itself)
  ask   permission prompt (terminal, or the phone through Remote Control); beats allow rules
  none  no output: allow rules, auto mode and the other fleet hooks decide
It never answers "allow". A hook error is a deny (fail closed).

What asks:
  - every tool call in a session started outside ~/workspace (not under cron)
  - file tools reading or writing outside ~/workspace. Reads of the fleet repos, Claude's project
    files and /tmp, and writes to Claude memory, caches and /tmp, pass.
  - file tools writing git internals, Claude settings or shell rc files inside ~/workspace
  - Bash that deletes, moves or overwrites anything outside ~/workspace; that deletes ~/workspace,
    a dir 1-2 levels under it, or a .git dir; docker bind mounts of outside paths (writable);
    docker volume removal or prune; ddev delete / clean of anything but a test slot (-t<n>)
  - destructive MCP tools (delete/clear/remove/...), Cloudflare API execute, Artifact delete
Bash parsing is best effort: a script, an interpreter or an unresolvable variable can hide a target.
Auto mode's classifier is the second line there.
Tests: host-lock-hook.test.sh
"""
import json
import os
import re
import shlex
import sys

HOME = "/home/lucas"
ZONE = HOME + "/workspace"
# Projects in ~/workspace that are symlinks resolve here (ntotankM1, hyva, mageos, protank, ...).
# Fleet environment repos are trusted work folders too (Lucas 2026-12-04: "getting tiresome
# having to say yes all the time for environment edits"). Wipe guards still apply inside them.
ENV_REPOS = [HOME + "/claude-skills-central", HOME + "/claude-plugins-central",
             HOME + "/claude-code-drupal-agents", HOME + "/claude-code-magento-agents",
             HOME + "/claude-code-node-agents", HOME + "/claude-code-python-agents"]
ZONES = [ZONE, "/home/large/workspace_extra"] + ENV_REPOS

# Never through Claude's file tools, from any session. Matched on the resolved path.
SECRETS = [
    HOME + "/.ssh", HOME + "/.gnupg", HOME + "/.aws", HOME + "/.docker", HOME + "/.kube",
    HOME + "/.netrc", HOME + "/.git-credentials", HOME + "/.Xauthority",
    HOME + "/.claude.json", HOME + "/.claude/.credentials.json", HOME + "/.claude/sessions",
    HOME + "/.config/gh", HOME + "/.config/billing-bridge", HOME + "/.config/x11-untrusted",
    HOME + "/.config/craftready-youtube", HOME + "/.config/graphiti-offsite.env",
    HOME + "/.config/monitor-notify.env", HOME + "/.config/google-chrome", HOME + "/.mozilla",
    HOME + "/.local/share/keyrings", HOME + "/.pb-graphiti", HOME + "/.ddev/homeadditions/.Xauthority",
    "/etc/claude-code", "/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/sudoers.d", "/root",
    "/var/run/docker.sock", "/run/docker.sock", "/run/user/1000", "/tmp/.X11-unix", "/tmp/cc-socks",
]
# Outside the zone, readable by file tools without asking.
READ_OK = [HOME + "/.claude/projects", HOME + "/.claude/plugins", "/tmp"]
# Outside the zone, fine to write or delete in (scratch, caches, Claude's memory files).
WRITE_OK = ["/tmp", "/var/tmp", HOME + "/.cache", "/dev/null", "/dev/stdout", "/dev/stderr",
            "/dev/tty", "/dev/fd", "/proc/self/fd"]
MEMORY_DIR = re.compile("^" + re.escape(HOME) + r"/\.claude/projects/[^/]+/memory(/|$)")
# File-tool writes inside the zone that still ask: repo internals and Claude's own permissions.
WRITE_ASK_IN_ZONE = re.compile(
    r"/\.git(/|$)"
    r"|/\.claude/(settings[^/]*\.json|rules-disable|hooks)(/|$)"
    r"|^" + re.escape(HOME) + r"/claude-skills-central/host/settings[^/]*\.json$"  # live host settings
    r"|/\.(bash|zsh)rc$|/\.profile$|/\.gitconfig$"
)

FILE_READ = {"Read", "Glob", "Grep", "LSP", "NotebookRead"}
FILE_WRITE = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
# The gate lets these through: they only talk to Lucas or plan work; any tool they lead to is gated.
GATE_EXEMPT = {"AskUserQuestion", "TodoWrite", "ToolSearch", "EnterPlanMode", "ExitPlanMode",
               "TaskCreate", "TaskUpdate", "TaskList", "TaskGet", "TaskOutput", "TaskStop",
               "PushNotification", "SendFeedback", "ListAgents", "ScheduleWakeup"}
MCP_ASK = {"mcp__cloudflare-api__execute"}  # arbitrary Cloudflare API calls: DNS, zones, workers
MCP_DESTRUCTIVE = re.compile(
    r"(^|_)(delete|clear|remove|drop|destroy|purge|wipe|truncate|reset|revoke|uninstall|erase)(_|$)")
CRON_NAMES = {"cron", "crond", "anacron"}

# ---- Bash ----
SEPARATORS = {";", "&&", "||", "|", "&", "|&", "(", ")", ";;", "<(", ">("}
KEYWORDS = {"{", "}", "!", "if", "then", "else", "elif", "do", "while", "until", "time"}
REDIRECTS = {">", ">>", ">|", "&>", "&>>", ">&"}
INPUTS = {"<", "<<", "<<<", "<<-"}
WRAPPERS = {"sudo", "doas", "env", "nice", "nohup", "timeout", "command", "builtin", "exec",
            "stdbuf", "ionice", "busybox", "xargs"}
# Wrapper options that take a value (the value must not be read as the command).
VALUE_FLAGS = {"sudo": {"-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U"}, "env": {"-u", "-C", "-S"},
               "nice": {"-n"}, "ionice": {"-c", "-n", "-p"}, "timeout": {"-k", "-s"},
               "stdbuf": {"-i", "-o", "-e"}, "xargs": {"-I", "-n", "-P", "-L", "-s", "-d", "-a", "-E"}}
INTERPRETERS = re.compile(r"^(python[\d.]*|node|perl|ruby|php[\d.]*|deno|bun)$")
SHELLS = {"bash", "sh", "zsh", "dash"}
DELETERS = {"rm", "rmdir", "unlink", "shred", "srm", "trash", "trash-put", "gio"}
INTERP_DELETE = re.compile(
    r"rmtree|remove_dir_all|unlinkSync|rmSync|rmdirSync|os\.remove|os\.unlink|os\.rmdir"
    r"|\.unlink\(|fs\.rm|File\.delete|shutil\.move|FileUtils\.rm|unlink\(|rmdir\(")
PATH_LITERAL = re.compile(r"""(?<![\w.$:-])(~|\$HOME|\$\{HOME\}|/)[^\s'"`;|&<>(),]*""")
SLOT_NAME = re.compile(r"-t\d+$")


def out(decision, reason):
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": decision,
        "permissionDecisionReason": "host-lock: " + reason}}))
    sys.exit(0)


def under(p, root):
    return p == root or p.startswith(root.rstrip("/") + "/")


def zone_root(p):
    return next((z for z in ZONES if under(p, z)), None)


def in_zone(p):
    return zone_root(p) is not None


def resolve(p, cwd):
    p = os.path.expanduser(str(p))
    if not os.path.isabs(p):
        p = os.path.join(cwd, p)
    return os.path.realpath(p)


def glob_root(pattern, cwd):
    """The literal directory a glob pattern starts from."""
    m = re.search(r"[*?\[{]", pattern)
    head = pattern[:m.start()] if m else pattern
    if m:
        head = head.rsplit("/", 1)[0] if "/" in head else ""
    return resolve(head or ".", cwd)


def proc_chain():
    """[(pid, comm)] from this hook's parent up to init."""
    chain, pid = [], os.getppid()
    for _ in range(64):
        if pid <= 1:
            break
        try:
            with open(f"/proc/{pid}/stat") as f:
                stat = f.read()
        except OSError:
            break
        comm = stat[stat.index("(") + 1:stat.rindex(")")]
        ppid = int(stat[stat.rindex(")") + 2:].split()[1])
        chain.append((pid, comm))
        pid = ppid
    return chain


def session_dirs(data):
    """Every directory that might be where the session started. The gate trips if any is outside
    the zone: CLAUDE_PROJECT_DIR can come from settings env, the claude process cwd cannot."""
    dirs = []
    env_dir = os.environ.get("CLAUDE_PROJECT_DIR")
    if env_dir:
        dirs.append(os.path.realpath(env_dir))
    for pid, comm in proc_chain():
        if comm.startswith("claude"):
            try:
                dirs.append(os.path.realpath(os.readlink(f"/proc/{pid}/cwd")))
            except OSError:
                pass
            break
    if not dirs and data.get("cwd"):
        dirs.append(os.path.realpath(data["cwd"]))
    return dirs


def from_cron():
    return any(comm in CRON_NAMES for _, comm in proc_chain())


# ---- file tools ----
def tool_paths(tool, ti, cwd):
    paths = []
    for key in ("file_path", "notebook_path", "path"):
        v = ti.get(key)
        if isinstance(v, str) and v:
            paths.append(resolve(v, cwd))
    if tool == "Glob" and isinstance(ti.get("pattern"), str) and ti["pattern"].startswith(("/", "~")):
        paths.append(glob_root(ti["pattern"], cwd))
    for e in ti.get("edits") or []:  # MultiEdit
        if isinstance(e, dict) and isinstance(e.get("file_path"), str):
            paths.append(resolve(e["file_path"], cwd))
    if not paths:
        paths.append(os.path.realpath(cwd))
    return paths


def write_ok_outside(p):
    return any(under(p, w) for w in WRITE_OK) or bool(MEMORY_DIR.match(p))


def check_file(tool, ti, cwd):
    write = tool in FILE_WRITE
    for p in tool_paths(tool, ti, cwd):
        if in_zone(p):
            if write and WRITE_ASK_IN_ZONE.search(p):
                out("ask", f"{p} is git internals, Claude settings or a shell rc file")
            continue
        if write and write_ok_outside(p):
            continue
        if not write and any(under(p, r) for r in READ_OK):
            continue
        out("ask", f"{p} is outside ~/workspace ({'write' if write else 'read'})")


# ---- Bash ----
def strip_heredocs(text):
    """Drop here-document bodies: their lines are data, not commands."""
    lines, keep, delim = text.split("\n"), [], None
    for line in lines:
        if delim is not None:
            if line.strip() == delim:
                delim = None
            continue
        keep.append(line)
        m = re.search(r"(?<!<)<<-?(?!<)\s*(['\"]?)([A-Za-z_][\w-]*)\1", line)
        if m:
            delim = m.group(2)
    return "\n".join(keep)


def tokenize(text):
    text = strip_heredocs(text).replace("\\\n", " ").replace("\n", " ; ")
    lex = shlex.shlex(text, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


def expand(tok, cwd):
    """Resolved absolute path for a word, or None when a variable or substitution hides it."""
    t = re.sub(r"^(\$\{HOME\}|\$HOME)(?=/|$)", HOME, tok)
    if cwd:
        t = re.sub(r"^(\$\{PWD\}|\$PWD)(?=/|$)", cwd, t)
    if "$" in t or "`" in t:
        return None
    t = os.path.expanduser(t)
    if not os.path.isabs(t):
        if not cwd:
            return None
        t = os.path.join(cwd, t)
    return os.path.realpath(t)


def outside(p):
    """True when changing p means changing something outside ~/workspace that matters."""
    if any(under(p, s) for s in SECRETS):
        return True
    if in_zone(p):
        return False
    return not write_ok_outside(p)


def depth_in_zone(p):
    z = zone_root(p)
    return 0 if p == z else p[len(z) + 1:].count("/") + 1


def is_project_root(p):
    return os.path.isdir(os.path.join(p, ".git")) or os.path.isfile(os.path.join(p, ".ddev", "config.yaml"))


def protected_dir(p):
    """~/workspace itself, a top-level folder in it, or a project (git or DDEV) root."""
    return p in ZONES or (in_zone(p) and os.path.isdir(p)
                          and (depth_in_zone(p) == 1 or is_project_root(p)))


def zone_wipe(tok, p):
    """Deleting ~/workspace, a top-level folder, a project root or everything in one, or a .git dir."""
    if not in_zone(p):
        return False
    if p in ZONES or os.path.basename(p) == ".git":
        return True
    if re.search(r"[*?\[]", tok):  # a glob directly inside a protected dir empties it
        root = glob_root(p, ZONE)
        return protected_dir(root) and os.path.dirname(p) == root
    return protected_dir(p)


def split_segments(tokens):
    seg = []
    for t in tokens:
        if t in SEPARATORS:
            if seg:
                yield seg
            seg = []
        else:
            seg.append(t)
    if seg:
        yield seg


def nonopt(args):
    out_, dash = [], False
    for a in args:
        if not dash and a == "--":
            dash = True
            continue
        if dash or not a.startswith("-") or a == "-":
            out_.append(a)
    return out_


def value_after(args, *flags):
    vals = []
    for i, a in enumerate(args):
        for f in flags:
            if a == f and i + 1 < len(args):
                vals.append(args[i + 1])
            elif f.startswith("--") and a.startswith(f + "="):
                vals.append(a[len(f) + 1:])
    return vals


def strip_wrappers(words):
    """Drop leading keywords, VAR=x assignments and wrapper commands. Returns (words, via_xargs)."""
    xargs = False
    while words:
        if words[0] in KEYWORDS or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
            words = words[1:]
            continue
        name = os.path.basename(words[0])
        if name in WRAPPERS:
            xargs = xargs or name == "xargs"
            words = words[1:]
            while words and (words[0].startswith("-") or re.match(r"^[A-Za-z_]\w*=", words[0])):
                flag = words.pop(0)
                if flag in VALUE_FLAGS.get(name, ()) and words:
                    words.pop(0)
            if name == "timeout" and words and re.match(r"^\d", words[0]):
                words = words[1:]
            continue
        break
    return words, xargs


def ddev_project(cwd):
    cur = cwd
    while cur and cur != "/":
        if os.path.isfile(os.path.join(cur, ".ddev", "config.yaml")):
            return os.path.basename(cur)
        cur = os.path.dirname(cur)
    return ""


def command_targets(cmd, args, cwd):
    """(deletes, writes, ask_reason): words a command deletes and words it writes."""
    deletes, writes = [], []
    if cmd in DELETERS:
        deletes = nonopt(args[1:] if cmd == "gio" else args)
    elif cmd == "mv":  # sources disappear from where they were; the destination is written
        target = value_after(args, "-t", "--target-directory")
        rest = [a for a in nonopt(args) if a not in target]
        deletes, writes = (rest, target) if target else (rest[:-1], rest[-1:])
    elif cmd in ("cp", "install", "ln", "rsync"):  # rsync --delete only removes inside the destination
        target = value_after(args, "-t", "--target-directory")
        rest = [a for a in nonopt(args) if a not in target and not (cmd == "rsync" and ":" in a)]
        writes = target or rest[-1:]
    elif cmd == "tee":
        writes = nonopt(args)
    elif cmd == "dd":
        writes = [a[3:] for a in args if a.startswith("of=")]
    elif cmd == "truncate":
        vals = set(value_after(args, "-s", "--size", "-r", "--reference"))
        deletes = [a for a in nonopt(args) if a not in vals]
    elif cmd in ("chmod", "chown", "chgrp"):
        rest = nonopt(args)
        writes = rest if any(a.startswith("--reference") for a in args) else rest[1:]
    elif cmd == "sed":
        if any(re.match(r"^-[a-zA-Z]*i", a) or a.startswith("--in-place") for a in args):
            scripts = set(value_after(args, "-e", "--expression", "-f", "--file"))
            rest = [a for a in nonopt(args) if a not in scripts]
            writes = rest if scripts else rest[1:]
    elif cmd == "perl":
        if any(re.match(r"^-\w*i", a) for a in args):
            skip, rest = False, []
            for a in args:
                if skip:
                    skip = False
                    continue
                if re.match(r"^-\w*[eE]$", a):
                    skip = True
                    continue
                if not a.startswith("-"):
                    rest.append(a)
            writes = rest
    elif cmd == "find":
        if any(a in ("-delete", "-exec", "-execdir", "-ok", "-okdir") for a in args):
            starts = []
            for a in args:
                if a.startswith("-") or a in ("!", "\\(", "("):
                    break
                starts.append(a)
            writes = starts or ["."]  # contents only: never a zone wipe
    elif cmd == "tar":
        first = args[0] if args else ""
        mode = first.lstrip("-") if first and not first.startswith("--") else ""
        if "x" in mode or any(a in ("-x", "--extract", "--get") for a in args):
            writes = value_after(args, "-C", "--directory") or ["."]
        elif "c" in mode or any(a in ("-c", "--create") for a in args):
            writes = value_after(args, "-f", "--file")
            if not writes and "f" in mode:
                rest = nonopt(args[1:])
                writes = rest[:1]
    elif cmd == "unzip":
        writes = value_after(args, "-d") or ["."]
    elif cmd == "git":
        cdirs = value_after(args, "-C")
        sub = next((a for a in nonopt([x for x in args if x not in cdirs]) ), "")
        if sub in ("clean", "reset", "checkout", "restore", "rm", "stash"):
            for d in cdirs:
                p = expand(d, cwd)
                if p and outside(p):
                    return [], [], f"git {sub} in {p}, outside ~/workspace"
    elif cmd == "docker":
        return docker_check(args, cwd)
    elif cmd == "ddev":
        return [], [], ddev_check(args, cwd)
    return deletes, writes, None


def docker_check(args, cwd):
    words = nonopt(args)
    sub = words[0] if words else ""
    sub2 = words[1] if len(words) > 1 else ""
    if sub == "container" and sub2 in ("run", "create"):
        sub = sub2
    if sub in ("run", "create"):
        mounts = value_after(args, "-v", "--volume")
        mounts += [a[2:] for a in args if a.startswith("-v") and len(a) > 2 and not a.startswith("--")]
        for m in mounts:
            parts = m.split(":")
            src, opts = parts[0], (parts[2] if len(parts) > 2 else "")
            if src.startswith(("/", "~", ".", "$")):
                p = expand(src, cwd)
                if p and outside(p) and "ro" not in opts.split(","):
                    return [], [], f"docker mounts {p} (outside ~/workspace) writable"
        for m in value_after(args, "--mount"):
            kv = dict(x.split("=", 1) if "=" in x else (x, "1") for x in m.split(","))
            src = kv.get("source") or kv.get("src") or ""
            ro = any(k in kv for k in ("readonly", "ro"))
            if src.startswith(("/", "~", ".", "$")):
                p = expand(src, cwd)
                if p and outside(p) and not ro:
                    return [], [], f"docker mounts {p} (outside ~/workspace) writable"
    if sub == "volume" and sub2 in ("rm", "remove", "prune"):
        return [], [], "docker volume removal (DDEV databases live in volumes)"
    if sub == "system" and sub2 == "prune" and "--volumes" in args:
        return [], [], "docker system prune --volumes (DDEV databases live in volumes)"
    if sub == "compose" and "down" in words and any(a in ("-v", "--volumes") for a in args):
        return [], [], "docker compose down --volumes"
    return [], [], None


def ddev_check(args, cwd):
    words = nonopt(args)
    sub = words[0] if words else ""
    if sub == "delete":
        if any(a in ("-a", "--all") for a in args):
            return "ddev delete --all"
        projects = words[1:] or [ddev_project(cwd)]
        for p in projects:
            if not SLOT_NAME.search(p):
                return f"ddev delete {p or '(current project)'} removes its database; only test slots (-t<n>) pass"
    if sub == "stop" and any(a in ("--remove-data", "-R") or re.match(r"^-[a-zA-Z]*R", a) for a in args):
        for p in words[1:] or [ddev_project(cwd)]:
            if not SLOT_NAME.search(p):
                return f"ddev stop --remove-data {p or '(current project)'} removes its database"
    if sub == "clean":
        return "ddev clean removes snapshots and images"
    if sub == "snapshot" and any(a.startswith("--cleanup") or a == "-C" for a in args):
        return "ddev snapshot --cleanup removes snapshots"
    return None


def path_literals(text, cwd):
    for m in PATH_LITERAL.finditer(text):
        p = expand(m.group(0), cwd)
        if p:
            yield p


def bash_check(command, cwd, depth=0):
    """Reason to ask, or None."""
    try:
        tokens = tokenize(command)
    except ValueError:
        if re.search(r"\b(rm|rmdir|shred|unlink|mv|truncate|dd)\b", command):
            for p in path_literals(command, cwd):
                if outside(p):
                    return f"cannot parse the command and it names {p}, outside ~/workspace"
        return None
    unknown_delete = None
    for seg in split_segments(tokens):
        words, redirect_targets, i = [], [], 0
        while i < len(seg):
            t = seg[i]
            if t in REDIRECTS:
                nxt = seg[i + 1] if i + 1 < len(seg) else ""
                if not (t == ">&" and (nxt.isdigit() or nxt == "-")):
                    redirect_targets.append(nxt)
                i += 2
                continue
            if t in INPUTS:
                i += 2
                continue
            words.append(t)
            i += 1
        for t in redirect_targets:
            p = expand(t, cwd)
            if p and outside(p):
                return f"redirect writes {p}, outside ~/workspace"
        words, via_xargs = strip_wrappers(words)
        if not words:
            continue
        cmd, args = os.path.basename(words[0]), words[1:]
        cflag = next((k for k, a in enumerate(args) if re.match(r"^-[a-zA-Z]*c[a-zA-Z]*$", a)), None)
        if cmd in SHELLS and cflag is not None:
            idx = cflag
            if idx + 1 < len(args) and depth < 3:
                r = bash_check(args[idx + 1], cwd, depth + 1)
                if r:
                    return r
            continue
        if cmd == "eval" and depth < 3:
            r = bash_check(" ".join(args), cwd, depth + 1)
            if r:
                return r
            continue
        if cmd in ("cd", "pushd"):
            target = nonopt(args)[:1]
            cwd = expand(target[0], cwd) if target and target[0] != "-" else (HOME if not target else None)
            continue
        deletes, writes, reason = command_targets(cmd, args, cwd)
        if reason:
            return reason
        if via_xargs and (deletes or writes or cmd in DELETERS or cmd in ("mv", "cp", "chmod", "chown")):
            unknown_delete = unknown_delete or f"xargs {cmd}"
        for t in deletes:
            p = expand(t, cwd)
            if p is None:
                unknown_delete = unknown_delete or f"{cmd} {t}"
                continue
            if outside(p):
                return f"{cmd} removes or moves {p}, outside ~/workspace"
            if zone_wipe(t, p):
                return f"{cmd} removes {p}: ~/workspace, a top-level folder, a project root or a .git dir"
        for t in writes:
            p = expand(t, cwd)
            if p and outside(p):
                return f"{cmd} changes {p}, outside ~/workspace"
    if unknown_delete:
        for p in path_literals(command, cwd):
            if outside(p):
                return f"cannot tell what `{unknown_delete}` removes, and the command names {p}"
    if any(INTERPRETERS.match(os.path.basename(t)) for t in tokens) and INTERP_DELETE.search(command):
        for p in path_literals(command, cwd):
            if outside(p):
                return f"script code deletes or moves files and names {p}, outside ~/workspace"
    return None


def check_mcp(tool):
    if tool in MCP_ASK:
        out("ask", f"{tool} runs an arbitrary Cloudflare API call (DNS, zones, workers)")
    verb = tool.rsplit("__", 1)[-1].lower()
    if MCP_DESTRUCTIVE.search(verb):
        out("ask", f"{tool} deletes or clears data")


def main():
    raw = sys.stdin.read()
    if not raw.strip():
        out("deny", "empty hook input (fail closed)")
    data = json.loads(raw)
    tool = data.get("tool_name") or ""
    ti = data.get("tool_input") or {}
    if not tool or not isinstance(ti, dict):
        out("deny", "unparseable hook input (fail closed)")
    cwd = data.get("cwd") or os.getcwd()

    # Secrets first: deny beats everything, in every session.
    if tool in FILE_READ or tool in FILE_WRITE:
        for p in tool_paths(tool, ti, cwd):
            if any(under(p, s) for s in SECRETS):
                out("deny", f"{p} is a protected secret or lock path")

    # Session gate: started outside ~/workspace. Every tool call needs a human, except under cron.
    if tool not in GATE_EXEMPT and not from_cron():
        for d in session_dirs(data):
            if not in_zone(d):
                out("ask", f"session started outside ~/workspace ({d}); every action needs your approval")

    if tool in FILE_READ or tool in FILE_WRITE:
        check_file(tool, ti, cwd)
    elif tool == "Bash":
        reason = bash_check(str(ti.get("command") or ""), os.path.realpath(cwd))
        if reason:
            out("ask", reason)
    elif tool in ("Artifact", "ArtifactData", "ArtifactComments"):
        if (ti.get("action") or "") == "delete":
            out("ask", f"{tool} delete")
    elif tool.startswith("mcp__"):
        check_mcp(tool)
    sys.exit(0)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:  # fail closed
        out("deny", f"hook error {type(e).__name__}: {e}")
