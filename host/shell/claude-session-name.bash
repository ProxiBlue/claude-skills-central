# shellcheck shell=bash
# Fleet session naming for Claude sessions started at Lucas's host terminal (sourced from ~/.bashrc).
#
# Lucas 2026-11-26: "name each session of claude on startup ... html-16 is meaningless".
# scripts/claude-session-name picks the name ("host-ops" if none live, else "host-workspace" in ~/workspace; "host-home" in ~; "host-<project>"; -2/-3 for duplicates) and
# prints nothing for -p/--print, -n/--name and subcommands; Claude reads CLAUDE_CODE_SESSION_NAME
# when it registers the session. Name one yourself:  claude -n <name>   (or /rename inside).
# Container sessions get the same from .ddev/commands/web/claude (`ddev claude`).

claude() {
    # Host lock (Lucas 2026-11-27): outside ~/workspace the managed lock hook makes every action ask.
    # Projects symlinked into /home/large/workspace_extra count as the workspace.
    case "$(pwd -P)/" in
        "$HOME/workspace/"*|/home/large/workspace_extra/*) ;;
        *) echo "host-lock: outside ~/workspace; every action will need your approval" >&2 ;;
    esac
    local namer="$HOME/claude-skills-central/scripts/claude-session-name" name=""
    if [ -z "${CLAUDE_CODE_SESSION_NAME:-}" ] && [ -x "$namer" ]; then
        name="$("$namer" "$@" 2>/dev/null)" || name=""
    fi
    if [ -n "$name" ]; then
        # The env var only sets the peer-registry name (SendMessage / ListAgents). The prompt box,
        # status line (.session_name) and terminal title read the session title, which only
        # --name or /rename sets (verified 2.1.321, 2026-11-30). Pass both. Skip --name when
        # resuming so a resumed session keeps its own title.
        local a resuming=0
        for a in "$@"; do
            case "$a" in -r|--resume|--resume=*|-c|--continue) resuming=1 ;; esac
        done
        if [ "$resuming" = 1 ]; then
            CLAUDE_CODE_SESSION_NAME="$name" command claude "$@"
        else
            CLAUDE_CODE_SESSION_NAME="$name" command claude --name "$name" "$@"
        fi
    else
        command claude "$@"
    fi
}
