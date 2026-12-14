#!/bin/bash
# PreToolUse Bash hook — blocks ElevenLabs calls that spend characters unless they go
# through a voicing script that checks the monthly budget first.
#
# Lucas 2026-12-02 (fleet rule, see rules/reference/elevenlabs-budget.md):
#   - never top up or buy extra ElevenLabs credits;
#   - showcase/promo videos stop at 80% of the month's characters;
#   - the last 20% is kept for help videos (a tool's own guide video);
#   - at the limit a plan's video task becomes a `video` ticket and is marked done.
# Trigger: 2026-12-02 the quota ran out (2 characters left, reset 2026-12-17) and the
# Pattern Decoder video was left unvoiced.
#
# Budget checks live in the voicing script (reference: pdftovec scripts/video/narrate.py,
# which reads GET /v1/user/subscription and refuses past 80% unless --help-video). A raw
# curl / SDK one-liner skips that check, so it is blocked here.
#
# Blocks (exit 2) a command that mentions ElevenLabs together with a character-spending
# call: text-to-speech, speech-to-speech, text-to-dialogue, sound generation, music,
# voice design, or the Python SDK's text_to_speech / generate().
# Allows: read-only calls (/v1/user/subscription, /v1/voices, /v1/models, /v1/history),
# and running a voicing script (a command that only passes ELEVENLABS_API_KEY to it).
#
# Per-project opt-out: line `elevenlabs-direct-guard` in <repo>/.claude/rules-disable.
# Defensive: NO `set -e`; silent no-op if jq is missing or the input is unparseable.

command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat 2>/dev/null)
[ -z "$INPUT" ] && exit 0

CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null)
[ -z "$CMD" ] && exit 0

# Only commands that can reach the API: its host, its auth header, or the Python SDK.
# A commit message or a `video` ticket body that merely names ElevenLabs is not a call.
printf '%s' "$CMD" | grep -qiE 'api\.elevenlabs\.io|xi-api-key|from elevenlabs|import elevenlabs|ElevenLabs\(' || exit 0

TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -n "$TOPLEVEL" ] && [ -f "$TOPLEVEL/.claude/rules-disable" ]; then
  grep -qx 'elevenlabs-direct-guard' "$TOPLEVEL/.claude/rules-disable" 2>/dev/null && exit 0
fi

SPEND='text-to-speech|text_to_speech|speech-to-speech|speech_to_speech|text-to-dialogue|text_to_dialogue|sound-generation|text_to_sound|sound_generation|/v1/music|text_to_music|text-to-voice|text_to_voice|voice-generation|\.generate\(|(^|[^a-z_.])generate\('
printf '%s' "$CMD" | grep -qiE "$SPEND" || exit 0

cat >&2 <<'EOF'
BLOCKED by elevenlabs-direct-guard.sh: a direct ElevenLabs call that spends characters.

Fleet rule (Lucas 2026-12-02, rules/reference/elevenlabs-budget.md):
  - Never top up or buy extra ElevenLabs credits.
  - Showcase/promo videos stop at 80% of the month's characters.
  - The last 20% is kept for help videos (a tool's own guide video).
  - At the limit, the plan's video task becomes a `video` ticket, marked done
    ("done: video ticketed #N"), and the feature ships without its video.
  - Videos stay voiced. Delayed, never published silent or captions-only.

Voice through the project's budget-checking script instead (pdftovec:
scripts/video/narrate.py; pass --help-video only for a tool's own guide video).
A project with no such script adds one first: GET /v1/user/subscription
(character_count, character_limit, next_character_count_reset_unix), count only the
uncached lines, refuse past 80% unless it is a help video, print the reset date.

STOP. Do not retry, rephrase, wrap (bash -c, eval, a heredoc script) or delegate this.
Do not read or edit this hook to get around it.
EOF
exit 2
