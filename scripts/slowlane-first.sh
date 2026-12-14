# shellcheck shell=bash
# Sourced by cron watchers that need a short text summary. Try slowlane first (the
# laptop's free small model behind the host queue on :8813); the caller falls back to
# headless claude when this returns non-zero. Lucas 2026-12-14: "everything that will
# decrease tokens must go in".
#
# slowlane_summary PROMPT_FILE TITLE MAX_WAIT_S
#   stdout: the answer, after one provenance line (a 4B model: the reader checks it)
#   rc 0 done; 3 busy or laptop down; 5 unreachable or no client; other = job failed
slowlane_summary() {
  local cli="${SLOWLANE_CLI:-$HOME/workspace/proxiblue/slowlane/client/slowlane.py}" out rc
  [ -f "$cli" ] || return 5
  out=$(timeout $(( $3 + 120 )) python3 "$cli" run --from host-cron --title "$2" \
    --prompt-file "$1" --max-wait "$3" --max-tokens 1200 2>/dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  [ -n "$out" ] || return 1
  printf '(summary by slowlane, a small local model: check it before acting)\n%s\n' "$out"
}
