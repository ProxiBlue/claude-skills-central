#!/bin/bash
# Test suite for elevenlabs-direct-guard.sh — feed PreToolUse Bash JSON, assert exit code.
# Run: bash elevenlabs-direct-guard.test.sh

HOOK="$(cd "$(dirname "$0")" && pwd)/elevenlabs-direct-guard.sh"
PASS=0; FAIL=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/plain" "$TMP/optout/.claude"
git -C "$TMP/optout" init -q 2>/dev/null
printf 'elevenlabs-direct-guard\n' >"$TMP/optout/.claude/rules-disable"

t() { # t <expected-exit> <desc> <command> [cwd]
  local expect="$1" desc="$2" cmd="$3" dir="${4:-$TMP/plain}"
  ( cd "$dir" && jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}' | bash "$HOOK" >/dev/null 2>&1 )
  local got=$?
  if [ "$got" = "$expect" ]; then PASS=$((PASS+1))
  else FAIL=$((FAIL+1)); echo "FAIL ($desc): expected exit $expect got $got — $cmd"; fi
}

# --- character-spending calls: blocked ---------------------------------------------------------
t 2 "curl text-to-speech"        'curl -s -X POST https://api.elevenlabs.io/v1/text-to-speech/abc123 -H "xi-api-key: $ELEVENLABS_API_KEY" -d @line.json -o out.mp3'
t 2 "curl tts stream"            'curl https://api.elevenlabs.io/v1/text-to-speech/abc/stream -d "{}"'
t 2 "xi-api-key only + tts"      'curl -H "xi-api-key: $K" https://example.test/v1/text-to-speech/x'
t 2 "speech-to-speech"           'curl -X POST https://api.elevenlabs.io/v1/speech-to-speech/abc -F audio=@a.mp3'
t 2 "text-to-dialogue"           'curl -X POST https://api.elevenlabs.io/v1/text-to-dialogue -d "{}"'
t 2 "sound generation"           'curl -X POST https://api.elevenlabs.io/v1/sound-generation -d "{}"'
t 2 "music"                      'curl -X POST https://api.elevenlabs.io/v1/music -d "{}"'
t 2 "python sdk convert"         'python3 -c "from elevenlabs.client import ElevenLabs; c=ElevenLabs(); c.text_to_speech.convert(voice_id=\"v\", text=\"hi\")"'
t 2 "python sdk generate"        'python3 -c "from elevenlabs import generate; generate(text=\"hi\")"'
t 2 "heredoc script"             $'python3 - <<\'EOF\'\nimport requests\nrequests.post("https://api.elevenlabs.io/v1/text-to-speech/v", json={"text": "hi"})\nEOF'
t 2 "bash -c wrapper"            'bash -c "curl -X POST https://api.elevenlabs.io/v1/text-to-speech/v -d @x"'
t 2 "UPPERCASE url"              'curl -X POST HTTPS://API.ELEVENLABS.IO/V1/TEXT-TO-SPEECH/V'

# --- allowed --------------------------------------------------------------------------------
t 0 "subscription check"         'curl -s https://api.elevenlabs.io/v1/user/subscription -H "xi-api-key: $ELEVENLABS_API_KEY"'
t 0 "voices list"                'curl -s https://api.elevenlabs.io/v1/voices -H "xi-api-key: $K" | jq ".voices[].name"'
t 0 "models list"                'curl -s https://api.elevenlabs.io/v1/models -H "xi-api-key: $K"'
t 0 "history list"               'curl -s https://api.elevenlabs.io/v1/history -H "xi-api-key: $K"'
t 0 "narrate script w/ key env"  'ELEVENLABS_API_KEY=$(cat ~/.elevenlabs) .venv/bin/python scripts/video/narrate.py specs/x.narration.json'
t 0 "narrate script help video"  '.venv/bin/python scripts/video/narrate.py specs/box-maker-guide.narration.json --help-video'
t 0 "grep for elevenlabs"        'grep -rn "elevenlabs" scripts/video/ | head'
t 0 "no elevenlabs at all"       'curl -X POST https://tts.example.test/v1/text-to-speech/x'
t 0 "unrelated generate"         'python3 scripts/generate_sitemap.py'
t 0 "commit msg names TTS"       'git commit -m "fix(video): check the ElevenLabs budget before text-to-speech"'
t 0 "video ticket body"          'gh issue create --label video --title "Voice the Pattern Decoder guide" --body "ElevenLabs at 80%: run text-to-speech after the reset"'
t 2 "sdk import + generate"      'python3 -c "import elevenlabs; elevenlabs.generate(text=\"hi\")"'
t 0 "opt-out repo"            'curl -X POST https://api.elevenlabs.io/v1/text-to-speech/v -d @x' "$TMP/optout"

# --- robustness ---------------------------------------------------------------------------------
r() { local expect="$1" desc="$2" json="$3"; printf '%s' "$json" | bash "$HOOK" >/dev/null 2>&1; local got=$?
  if [ "$got" = "$expect" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($desc): expected $expect got $got"; fi; }
r 0 "malformed json"   "not json"
r 0 "empty input"      ""
r 0 "no command"       '{"tool_name":"Bash","tool_input":{}}'

echo "elevenlabs-direct-guard: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
