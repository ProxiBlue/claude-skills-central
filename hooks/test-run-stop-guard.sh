#!/bin/bash
# PreToolUse Bash hook (HOST) — never stop / restart / remove a DDEV project,
# a test slot or Docker while a test suite is running in it.
#
# Lucas 2026-11-25: "prevent stop if tests are running". Origin: host-ops ran
# `ddev stop` on ntotankM1 on request while pps #428 runs were going in main + t1;
# nothing checked whether a suite was running in the target. pps runs are ~2h,
# a stop mid-run throws the whole run away.
#
# Blocks (exit 2) when the command would stop a target that has a running
# test run, as reported by scripts/tests-running:
#   ddev stop|restart|delete|rm [proj...] [--all|-a]  (no proj -> project of cwd)
#   ddev poweroff                                       -> every project
#   docker [container] stop|kill|rm|restart|pause <container...>
#   docker compose / docker-compose ... down|stop|kill|rm|restart|pause
#        (-p ddev-<proj>, or cwd inside <proj>/.ddev)
#   test-slot-destroy.sh <n|tN>                         -> <proj>-t<n> (no arg -> every slot)
#   systemctl|service restart|stop docker, reboot, shutdown, poweroff, halt,
#   systemctl reboot|poweroff|halt                      -> every project
# `cd <dir> && ...` in the same command is followed for the cwd.
#
# No opt-out and no env bypass on purpose: an agent must not be able to switch
# it off. Lucas overrides at his own terminal: `ddev --force stop <proj>`
# (host/shell/ddev-test-guard.bash) or `command ddev stop <proj>`.
#
# Test hooks: TEST_RUN_GUARD_SCANNER (scanner path), TEST_RUN_GUARD_DOCKER_FILE
# ("<name>\t<ddev project>" lines instead of `docker ps`).
# Defensive: no set -e; jq/python3/scanner missing or bad input -> silent no-op.

command -v jq >/dev/null 2>&1 || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

INPUT=$(cat 2>/dev/null)
[ -z "$INPUT" ] && exit 0
TOOL=$(printf '%s' "$INPUT" | jq -r '.tool_name // "Bash"' 2>/dev/null)
[ "$TOOL" = "Bash" ] || exit 0
CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null)
[ -z "$CMD" ] && exit 0

# Fast path: nothing that can stop anything.
printf '%s' "$CMD" | grep -qE 'ddev|docker|test-slot-destroy|reboot|shutdown|poweroff|halt|systemctl|service' || exit 0

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
SCANNER="${TEST_RUN_GUARD_SCANNER:-$HOOK_DIR/../scripts/tests-running}"
[ -x "$SCANNER" ] || exit 0

CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
[ -z "$CWD" ] && CWD=$(pwd)

GUARD_CMD="$CMD" GUARD_CWD="$CWD" GUARD_SCANNER="$SCANNER" python3 - <<'PY'
import json, os, re, shlex, subprocess, sys

cmd = os.environ["GUARD_CMD"]
cwd = os.environ["GUARD_CWD"]
scanner = os.environ["GUARD_SCANNER"]
ALL = "*"

def ddev_project(d):
    cur = os.path.abspath(os.path.expanduser(d or "/"))
    while True:
        cfg = os.path.join(cur, ".ddev", "config.yaml")
        if os.path.isfile(cfg):
            try:
                for line in open(cfg):
                    m = re.match(r"^name:\s*['\"]?([^'\"\s#]+)", line)
                    if m:
                        return m.group(1)
            except OSError:
                pass
            return os.path.basename(cur)
        if cur == "/":
            return None
        cur = os.path.dirname(cur)

def docker_names():
    f = os.environ.get("TEST_RUN_GUARD_DOCKER_FILE")
    try:
        text = open(f).read() if f else subprocess.run(
            ["docker", "ps", "-a", "--format", '{{.Names}}\t{{.Label "com.ddev.site-name"}}'],
            capture_output=True, text=True, timeout=10).stdout
    except Exception:
        text = ""
    m = {}
    for line in text.splitlines():
        p = line.split("\t")
        if len(p) >= 2 and p[1]:
            m[p[0]] = p[1]
    return m

def strip_heredocs(s):
    """Drop heredoc bodies: a commit message line saying 'reboot' is not a command."""
    out, lines, i = [], s.split("\n"), 0
    while i < len(lines):
        out.append(lines[i])
        m = re.search(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", lines[i])
        i += 1
        if m:
            while i < len(lines) and lines[i].strip() != m.group(1):
                i += 1
            i += 1
    return "\n".join(out)

def logical_lines(s):
    """Join physical lines until quotes balance (multi-line quoted args stay one arg)."""
    buf = ""
    for line in s.split("\n"):
        buf = buf + "\n" + line if buf else line
        try:
            shlex.split(buf)
        except ValueError:
            continue
        yield buf
        buf = ""
    if buf:
        yield buf

REDIR = re.compile(r"^(\d*|&)[<>]+&?\d*$")

def segments(s):
    """Simple commands as token lists, split at ; & | ( ) outside quotes."""
    for ll in logical_lines(strip_heredocs(s)):
        lex = shlex.shlex(ll, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        try:
            toks = list(lex)
        except ValueError:
            toks = ll.split()
        cur, i = [], 0
        while i < len(toks):
            tk = toks[i]
            nxt = toks[i + 1] if i + 1 < len(toks) else ""
            if tk and set(tk) <= set(";&|()"):
                if cur:
                    yield cur
                cur = []
            elif REDIR.match(tk) and not tk.isdigit():
                i += 1  # redirect op: its target (file or fd) is not an argument
            elif tk.isdigit() and REDIR.match(nxt) and not nxt.isdigit():
                pass  # the fd number in '2>/dev/null' / '2>&1'
            else:
                cur.append(tk)
            i += 1
        if cur:
            yield cur

def tokens(t):
    t = list(t)
    # strip wrappers: env assignments, sudo, command, exec, nohup, timeout N, env
    while t:
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", t[0]) or t[0] in ("sudo", "command", "exec", "nohup", "env", "builtin"):
            t.pop(0)
        elif t[0] == "timeout":
            t.pop(0)
            while t and (t[0].startswith("-") or re.match(r"^\d+[smhd]?$", t[0])):
                t.pop(0)
        else:
            break
    return t

targets = set()
reasons = []
dn = None
here = cwd
for seg in segments(cmd):
    t = tokens(seg)
    if not t:
        continue
    exe = os.path.basename(t[0])
    args = t[1:]
    if exe == "cd":
        dest = args[0] if args else "~"
        here = os.path.normpath(os.path.join(here, os.path.expanduser(dest)))
        continue
    if exe == "ddev" and args:
        verbs = [a for a in args if not a.startswith("-")]
        if not verbs:
            continue
        verb = verbs[0]
        if verb == "poweroff":
            targets.add(ALL); reasons.append("ddev poweroff stops every project")
        elif verb in ("stop", "restart", "delete", "rm", "remove"):
            rest = args[args.index(verb) + 1:]
            if "--all" in rest or "-a" in rest:
                targets.add(ALL); reasons.append(f"ddev {verb} --all")
            else:
                projs = [a for a in rest if not a.startswith("-")]
                if not projs:
                    p = ddev_project(here)
                    projs = [p] if p else []
                for p in projs:
                    targets.add(p); reasons.append(f"ddev {verb} {p}")
        continue
    if exe in ("docker", "docker-compose"):
        a = list(args)
        if exe == "docker-compose" or (a and a[0] == "compose"):
            if a and a[0] == "compose":
                a = a[1:]
            pname = None
            for i, x in enumerate(a):
                if x in ("-p", "--project-name") and i + 1 < len(a):
                    pname = a[i + 1]
                elif x.startswith("--project-name="):
                    pname = x.split("=", 1)[1]
            sub = [x for x in a if x in ("down", "stop", "kill", "rm", "restart", "pause")]
            if not sub:
                continue
            proj = None
            if pname and pname.startswith("ddev-"):
                proj = pname[5:]
            elif "/.ddev" in here + "/":
                proj = ddev_project(here)
            if proj:
                targets.add(proj); reasons.append(f"docker compose {sub[0]} ({proj})")
            continue
        if a and a[0] == "container":
            a = a[1:]
        if a and a[0] in ("stop", "kill", "rm", "restart", "pause"):
            verb = a[0]
            names = [x for x in a[1:] if not x.startswith("-")]
            if dn is None:
                dn = docker_names()
            for n in names:
                p = dn.get(n) or next((dn[k] for k in dn if k.startswith(n) and len(n) >= 4), None)
                if p:
                    targets.add(p); reasons.append(f"docker {verb} {n} ({p})")
        continue
    if exe == "test-slot-destroy.sh" or exe.endswith("test-slot-destroy.sh") or (exe == "bash" and args and args[0].endswith("test-slot-destroy.sh")):
        if exe == "bash":
            script, sargs = args[0], args[1:]
        else:
            script, sargs = t[0], args
        sdir = os.path.dirname(os.path.join(here, script)) if not os.path.isabs(script) else os.path.dirname(script)
        base = ddev_project(sdir) or ddev_project(here) or "pvcpipesupplies"
        slot = next((x for x in sargs if re.match(r"^t?\d+$", x)), None)
        if slot:
            p = f"{base}-t{slot.lstrip('t')}"
            targets.add(p); reasons.append(f"test-slot-destroy {p}")
        else:
            targets.add(f"{base}-t*"); reasons.append(f"test-slot-destroy (every {base} slot)")
        continue
    if exe in ("systemctl", "service"):
        s = " ".join(args)
        if re.search(r"\b(restart|stop)\b", s) and re.search(r"\bdocker(\.service|\.socket)?\b|\bcontainerd\b", s):
            targets.add(ALL); reasons.append(f"{exe} {s}")
        elif exe == "systemctl" and re.search(r"\b(reboot|poweroff|halt|kexec)\b", s):
            targets.add(ALL); reasons.append(f"systemctl {s}")
        continue
    if exe in ("reboot", "shutdown", "poweroff", "halt"):
        targets.add(ALL); reasons.append(exe)

if not targets:
    sys.exit(0)

try:
    runs = json.loads(subprocess.run([scanner, "--json"], capture_output=True, text=True, timeout=20).stdout or "[]")
except Exception:
    sys.exit(0)

def hit(r):
    for t in targets:
        if t == ALL or r.get("project") == t:
            return True
        if t.endswith("-t*") and re.match(re.escape(t[:-1]) + r"\d+$", r.get("project", "")):
            return True
    return False

blocking = [r for r in runs if hit(r)]
if not blocking:
    sys.exit(0)

def dur(s):
    h, rem = divmod(int(s), 3600); m = rem // 60
    return f"{h}h{m:02d}m" if h else f"{m}m"

def owner(o):
    if o.get("kind") == "claude":
        return f"claude session {o.get('name') or 'pid ' + str(o.get('pid'))}"
    return o.get("kind", "?")

lines = [f"  - {r['project']} [{r['slot']}] {r['kind']} running {dur(r['elapsed_s'])}, started by {owner(r.get('owner', {}))}: {r['label']}" for r in blocking]
sys.stderr.write(
    "BLOCKED by test-run-stop-guard: this would stop a test run that is in progress.\n"
    f"Command: {'; '.join(dict.fromkeys(reasons))}\n"
    "Running now:\n" + "\n".join(lines) + "\n"
    "Wait for the run to finish (`tests-running` shows what is still going), or ask the\n"
    "agent that owns it to stop it cleanly. Only Lucas overrides, at his own terminal:\n"
    "`ddev --force stop <project>` or `command ddev stop <project>`.\n"
)
sys.exit(2)
PY
exit $?
