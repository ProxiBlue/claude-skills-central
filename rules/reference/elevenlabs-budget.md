---
paths:
  - "**/narrate.py"
  - "**/*.narration.json"
  - "**/scripts/video/**"
  - "**/hooks/elevenlabs-direct-guard.sh"
---
# SUPERSEDED 2026-12-03 — see `local-voice.md`

ElevenLabs is retired. Every voice-over now goes through the shared self-hosted voice service (`local-voice.md`, skill `local-voice`). This file stays only as history of the budget rule that applied while ElevenLabs was in use (2026-12-02 to 2026-12-03).

# ElevenLabs budget: promo videos stop at 80%, help videos keep the last 20%

Lucas 2026-12-02, fleet-wide. Trigger: on 2026-12-02 the month's quota ran out (2 characters
left, reset 2026-12-17), and the Pattern Decoder video was left unvoiced.

## The rule

- **Never top up** or buy extra ElevenLabs credits. Not to finish a video, not "just this once".
- **Showcase and promo videos stop** when the month's character usage would pass **80%**.
- **The last 20% is kept for help videos**: a tool's own guide video for the site's help.
- **At the limit, a plan's video task becomes a follow-up ticket.** In pdftovec that is a
  GitHub issue labelled `video`. Mark the task done in the plan as `done: video ticketed #N`, and
  the feature ships without its video. A missing video never blocks a feature.
- **Videos stay voiced.** Never captions-only, never published silent. They wait for the reset.

## How to check before voicing

Voice only through a script that checks the budget first. The reference is pdftovec
`scripts/video/narrate.py` (tests: `tests/test_video_narrate.py`):

1. `GET https://api.elevenlabs.io/v1/user/subscription` → `character_count`,
   `character_limit`, `next_character_count_reset_unix`.
2. Count only the lines that will actually be sent (skip cached audio).
3. If `character_count + new_characters > 0.8 * character_limit`, refuse unless it is a help
   video (`--help-video`). The refusal prints the reset date.
4. A help video may use the last 20%, never past 100%.

A project without such a script adds one before it voices anything. Don't voice with a raw curl
or SDK one-liner.

## Enforced

`hooks/elevenlabs-direct-guard.sh` (PreToolUse Bash, host and all four profiles) blocks commands
that call a character-spending endpoint directly: text-to-speech, speech-to-speech,
text-to-dialogue, sound generation, music, voice design, and the SDK's `text_to_speech` /
`generate()`. It does not block read-only calls (`/v1/user/subscription`, `/v1/voices`,
`/v1/models`, `/v1/history`), running the voicing script, or commit messages and tickets that
mention ElevenLabs. Opt-out line: `elevenlabs-direct-guard` in `.claude/rules-disable`.

Not enforceable by a hook: buying credits happens in a browser. The first bullet is the rule.
