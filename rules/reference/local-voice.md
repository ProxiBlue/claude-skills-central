---
paths:
  - "**/narrate.py"
  - "**/*.narration.json"
  - "**/scripts/video/**"
  - "**/docs/videos/**"
  - "**/hooks/elevenlabs-direct-guard.sh"
---
# Voice-overs: the local voice only (replaces the ElevenLabs budget rule)

Lucas 2026-12-03: "qwen06b-gpu-elref works for me. we need to swap over everywhere to using this."
Trigger: ElevenLabs ran out twice (Starter, then Creator on 2026-12-02 with 2 characters left),
and videos sat unvoiced until the 17 Dec reset.

## The rule

- **Every voice-over goes through the shared host service `voice-local`** (Qwen3-TTS 0.6B,
  Apache-2.0, voice `lucas`). From a container: `http://host.docker.internal:8811`; on the host:
  `http://127.0.0.1:8811`. How to use it: skill `local-voice` (proxiblue-skills).
- **Whole video, any project:** `curl -s http://host.docker.internal:8811/client/narrate.py -o /tmp/narrate.py`
  then `python3 /tmp/narrate.py <narration.json> <silent.mp4> <out.mp4>`. The service voices and
  mixes; the project needs no ffmpeg or TTS packages.
- **ElevenLabs is retired.** No new characters, never top up, never call it. Old ElevenLabs clips
  stay in their caches so older videos can still be re-mixed. `elevenlabs-direct-guard.sh` keeps
  blocking character-spending calls.
- **Still true:** every video is voiced (never silent, never captions-only), and Lucas watches it
  before anything is uploaded (private first).
- **No quota means no budget triage.** A video task is never deferred for cost. If the service is
  down or refuses, the task is not done: fix it (host session) or ask the host, never ship silent.
- **GPU sharing:** the service loads on demand and unloads after 2 idle minutes. When Ollama
  (Graphiti) holds the GPU it falls back to CPU (10-27x real time). Don't voice during the
  Graphiti ingest, 02:45-05:45 AWST.
- **Wrong pronunciation:** fix it in the voice's shared lexicon on the host
  (`~/workspace/proxiblue/voice-local/voices/lucas/lexicon.json`, then restart the service), never
  by misspelling the narration. Containers ask the host (`[peer-ask]` to `host-ops`).
- **The voice, model and service are host-owned.** Changing them (new reference recording, model,
  settings) is a host task with an A/B listen by Lucas. Reference: `voice-local/README.md`.

## Feature how-to videos: go-live steps only

Fleet-wide HCF rule (Lucas 2026-12-03, amended 2026-12-08): see `hcf-plan-orchestrate.md` →
"How-to videos and docs/tutorials: go-live steps". Record and voice a feature video only from the
final committed build, never mid-plan; `/deploy-check` asks "make video tutorial / video docs?" at
the merge to live or uat. The local voice is what makes the video affordable.
