# shellcheck shell=bash
# ddev test-run stop guard for Lucas's own terminal (sourced from ~/.bashrc).
#
# Lucas 2026-11-25: "prevent stop if tests are running". `ddev stop|restart|
# delete|rm|poweroff` is refused while a test run is in progress in a project it
# would stop (scripts/tests-running finds runs in every DDEV container).
# Override on purpose:   ddev --force stop <project>     (or: command ddev ...)
# The Claude side is hooks/test-run-stop-guard.sh (blocks --force too).
#
# _ddev_test_guard "$@"  -> 0 = go ahead, 1 = refused (message on stderr).

_ddev_test_guard_proj() {
    local d="$PWD"
    while [ "$d" != "/" ] && [ -n "$d" ]; do
        if [ -f "$d/.ddev/config.yaml" ]; then
            awk -F'[:#]' '/^name:/{gsub(/[[:space:]"'\'']/,"",$2); print $2; exit}' "$d/.ddev/config.yaml"
            return
        fi
        d="$(dirname "$d")"
    done
}

_ddev_test_guard() {
    local verb="" a
    for a in "$@"; do
        case "$a" in -*) ;; *) verb="$a"; break ;; esac
    done
    case "$verb" in
        stop|restart|delete|rm|remove|poweroff) ;;
        *) return 0 ;;
    esac
    command -v tests-running >/dev/null 2>&1 || return 0

    local all=0 seen=0 p
    local -a projs=() check=()
    if [ "$verb" = poweroff ]; then
        all=1
    else
        for a in "$@"; do
            if [ "$seen" = 1 ]; then
                case "$a" in
                    --all|-a) all=1 ;;
                    -*) ;;
                    *) projs+=("$a") ;;
                esac
            fi
            [ "$a" = "$verb" ] && seen=1
        done
        if [ "$all" = 0 ] && [ "${#projs[@]}" = 0 ]; then
            p="$(_ddev_test_guard_proj)"
            [ -n "$p" ] && projs+=("$p")
        fi
    fi
    if [ "$all" = 0 ]; then
        [ "${#projs[@]}" = 0 ] && return 0
        for p in "${projs[@]}"; do check+=(--project "$p"); done
    fi

    local out
    out="$(tests-running --check "${check[@]}")" && return 0
    {
        echo "ddev $verb refused: a test run is in progress in what this would stop."
        printf '%s\n' "$out"
        echo "Wait for it (tests-running shows what is still going), or force it:"
        echo "  ddev --force $*"
    } >&2
    return 1
}
