#!/usr/bin/env bash
# Combined statusline: ccusage (line 1) + extra info (line 2+).
# Resolves sibling extra script via SCRIPT_DIR so it works on host or in ddev.

input=$(cat)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ccusage re-reads every transcript on a cache miss (~3.5 CPU-s). Its own cache
# defaults to 1 s, so with refreshInterval 5 and several sessions it ate ~3 cores
# (2026-12-08). Cache 60 s; call the installed binary, npx only as fallback.
if command -v ccusage >/dev/null 2>&1; then
  printf '%s' "$input" | ccusage statusline --refresh-interval 60 2>/dev/null
else
  printf '%s' "$input" | npx ccusage statusline --refresh-interval 60 2>/dev/null
fi
printf '%s' "$input" | bash "$SCRIPT_DIR/statusline-extra.sh"
# Mirror a compact one-liner into GNU screen's bottom status bar (%h). Writes to
# /dev/tty, not stdout; no-op unless TERM=screen*. See statusline-screen.sh.
printf '%s' "$input" | bash "$SCRIPT_DIR/statusline-screen.sh"
