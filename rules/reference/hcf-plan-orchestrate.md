---
paths:
  - ".claude/plans/**"
  - "plans/**"
  - "**/hooks/host-takeover-guard.py"
---

# HCF plan-orchestrate — MANDATORY pb-hcf wire (replaces legacy overlay)

For any plan orchestration in a Magento / Mage-OS project, the project MUST be wired with `/pb-hcf:wire` first. After that, `/hcf:plan-orchestrate` runs natively — **no wrapper.**

This rule supersedes the earlier mandate to use the retired wrapper skill (a wrapper around HCF). The wrapper has been retired in favour of context wiring + HCF v2's frontmatter-based hook pipeline.

## What changed (2026-06-30 — HCF v2.0.0 alignment)

HCF v2.0.0 (released 2026-06-26) **retired `.claude/pipeline.md`**. Agents now declare hook membership via YAML frontmatter (`phase:` / `order:` / `mode:`) — see [HOOKS.md upstream](https://github.com/markshust/hcf#pipeline). HCF actively blocks `plan-create` / `plan-orchestrate` while a legacy `pipeline.md` exists (SessionStart notice + PreToolUse + UserPromptExpansion gates), unblocked by `/hcf:project-update`.

pb-hcf v0.3.0 lines up:
- `/pb-hcf:wire` no longer writes `pipeline.md`. It refuses to run while a legacy `pipeline.md` exists and points the user at `/hcf:project-update` first.
- Bundled pb-hcf agents (`codegraph-reviewer`, `security-quorum`) are enrolled into HCF's `post-implementation` hook **only when** the user passes `--enable=<name>[,<name>]` (or `--enable-all`). Default: dormant — matches HCF's `standards-enforcer` convention.

| Substitution from the old overlay | New home in HCF v2 |
|---|---|
| (A) codegraph-reviewer (per-task) | `.claude/agents/codegraph-reviewer.md` with `phase: post-implementation`, `order: 30`, `mode: single` (whole-diff at plan-end). For per-batch cadence, switch `phase` to `post-batch`. |
| (B) test deferral | **Not yet rehomed.** Currently uses HCF defaults. Mitigate per-project via `.claude/testing.md` scoping — see "Open concern" below. |

## Who runs a project's plan: the project session, never the host (Lucas 2026-12-02)

Plan-create, plan-orchestrate and the HCF workers (tdd-worker, standards-enforcer,
devils-advocate) for a project run **in that project's own container session only**. A host
session assists: host-only ops, answers, and security calls on requests. It never orchestrates a
project's plan, spawns its workers, commits in its worktrees, or takes over a task or handover.
A plan or task that needs a new owner goes to another session of the same project. If none is
live, it goes to a chatroom thread for that project, never to the host.

Enforced by `hooks/host-takeover-guard.py` (host only). It blocks the Skill call, the worker
spawns and git writes in project repos and worktrees. Full rule: `peer-messaging.md` → "Host
assists, never takes over". Trigger: 2026-12-01, a host session ran a tdd-worker for pdftovec
task 016 in the project worktree.

## How-to videos and docs/tutorials: go-live steps (Lucas 2026-12-03, amended 2026-12-08, global)

"all features must get a narrated howto video that is part of its documentation" (12-03). Amended
12-08: "videos and docs/tutorials must always only ever come on the final steps. before go live. at
this point in a plan the features can change." and "at a git merge to live (or even uat) the
question must be asked: make video tutorial / video docs?". Every project, every stack.

- **Never a plan task.** How-to videos, Shorts, tutorials, user guides, help/docs pages and
  blog/forum posts go on the plan's go-live list (`## Go-live steps` in `_plan.md`, details in
  `_golive.md`), not in the task DAG. Docs a test enforces stay with the code task that adds the
  setting; a new package's README and CHANGELOG entries stay tasks too.
- **When.** After the full suite, the commit and `/verify-feature`, before the push, recorded from
  the final committed build (`git status` clean, HEAD = the commit going out) on dev or review.
- **Asked at the merge.** `/deploy-check` (the only push path to live/uat) runs `golive-check.py`
  and asks Lucas "make video tutorial / video docs?": now (stop the push, make them, re-run), after
  this push (items stay open, asked again next push), or not needed (ticked `skip: <reason>`).
  Ticked videos are checked there: README lines, narration, voiced mp4 with audio, no mp4 in git.

- **Scope.** Real features: anything a person uses. That means a new page, tool, flow, form,
  offer or pricing option, an admin screen, grid, action or setting, or a changed way of using
  one. Admin and staff videos stay private. **Exempt:** bug and security fixes, refactors,
  upgrades, copy changes, small additions (a notice, a social card), and tooling, CI, tests,
  docs or infra work. A line `howto-video: skip <reason>` in `_plan.md` overrides. Unsure = make
  the video.
- **Storage (owner decision).** The source lives in the repo in `docs/videos/<feature>/`: the
  Playwright recorder script, the assembly spec, `narration.json` and a `README.md` with
  `Voice:` and `Video:` lines. The rendered mp4 stays out of git (`docs/videos/*/out/`, ignored).
  It is uploaded unlisted or private (YouTube) by Lucas or by the project's own upload skill. The
  feature's doc page links it, or says `video: rendered, awaiting upload` until it is uploaded.
- **How it is made.** Record the finished, committed feature on dev or review (never live) at 1920x1080 with
  a visible cursor and demo data only. Assemble a silent mp4. Write `narration.json` in Lucas's
  voice style (`write_as_lucas`). Voice it with the local voice (next section).
- **Done** = the source is committed, the voiced mp4 is rendered with an audio track, the doc page
  links it or has the placeholder, and the mp4 path is in the handover for Lucas to watch.
  Uploading is his call.
- **Projects with their own video pipeline** keep it and its extra rules; the docs folder README
  points at it. Craft Ready, for example, keeps `scripts/video/`, the Short and the channel rules.
- **Enforced** on wired projects (pb-hcf 0.7.0): `post-plan-howto-video` (post-plan 28) moves any
  video/tutorial/user-docs task out of the DAG and writes `_golive.md`;
  `post-implementation-howto-video` (post-implementation 60) only checks the go-live list exists
  and never blocks; `post-commit-build-summary` lists the open items; `/deploy-check`
  (proxiblue-skills 0.7.0) asks the question and runs the mp4 checks. HCF plan-create (mirror
  2.0.3) has the `## Go-live steps` section in its `_plan.md` template.

## Voicing video tasks: the local voice (Lucas 2026-12-03)

Every video task is voiced through the shared self-hosted voice service on the host (skill
`local-voice`, full rule `local-voice.md`): Lucas's voice, with no quota and no per-character
cost. Voicing never waits for a credit reset, and a video is never ticketed for later over budget.
If the voice service is down, the video task is **not done**: fix it, or ask a live host session
(`host-ops`), which starts it. Never use ElevenLabs or any other TTS, and never ship a silent or
captions-only video. The ElevenLabs budget rule (`elevenlabs-budget.md`) is superseded.

## How to apply

When the user (or another skill) asks for plan orchestration:

- **Verify wire state first.** Check that `.claude/wires.json` exists at project root (written by `/pb-hcf:wire`). If missing, run `/pb-hcf:wire` first.
  - **Legacy `pipeline.md` present?** STOP and run `/hcf:project-update` first — it migrates any active entries into per-agent frontmatter (`.claude/agents/<name>.md` with `phase` stamped) and removes the file. THEN re-run `/pb-hcf:wire`. Both `pb-hcf:wire` and HCF itself refuse to operate around a legacy pipeline.md.
  - **Legacy `<!-- legacy plugin fence -->` fence in CLAUDE.md?** `/pb-hcf:wire` auto-migrates that part of the fence (independent of pipeline.md handling).
- **Invoke `/hcf:plan-orchestrate` directly.** HCF native is the default. No wrapper.
- **For the codegraph-reviewer behaviour**, run `/pb-hcf:wire --enable=codegraph-reviewer` once per project — copies the plugin agent to `.claude/agents/codegraph-reviewer.md` with `phase: post-implementation` stamped. HCF picks it up via frontmatter discovery; no other action needed.
- **For the security-quorum gate**, similarly `/pb-hcf:wire --enable=security-quorum`. Or `--enable-all` for both.
- **For per-domain agent guidance** (codegraph, graphiti, …): the wire installs `.claude/<domain>.md` playbooks and a single fenced section in `.claude/CLAUDE.md` pointing to them. HCF's default agents (devils-advocate, tdd-worker, standards-enforcer) auto-load CLAUDE.md and follow the pointers — they consult the right playbook for the right question.
- **Non-Magento projects** (Leaf PHP, etc.): `/hcf:plan-orchestrate` is fine. Wire is optional; only run `/pb-hcf:wire` if the project benefits from any of the wired playbooks (graphiti always applies; codegraph is Magento-only).

## Security-quorum FAIL / NEEDS-REVIEW = owner gate (hard stop)

Owner-directed 2026-09-24 (pvcpipesupplies #462), adopted fleet-wide 2026-09-26. Overrides HCF's post-implementation "fix and re-run" cadence **for `security-quorum` only** — simplify-pass, codegraph-reviewer, graphiti-reviewer etc. are unaffected.

On a `FAIL` or `NEEDS-REVIEW` verdict the orchestrator STOPS. No remediation task is written or run until the owner explicitly says go. Present the full result, uncompressed:

- Verdict + per-angle vote table (static / adversarial / defensive, R1 → R2, each rationale).
- Every finding with `file:line` and the impact reasoning.
- Dissents verbatim, including severity splits — never flatten a split into one number.
- Findings the quorum labels uncorroborated / unrebutted, with that label.
- What the quorum says is genuinely CLOSED, next to what remains.

Then offer options with trade-offs. The owner decides what gets fixed, ticketed, or accepted in writing. Re-running the quorum after an owner-approved fix is fine; choosing *what* to fix is not the agent's call. `PASS-WITH-NOTES`: show the notes, do not auto-remediate them; the run may continue.

**Scope = the change.** The quorum judges the security implications of the current plan / code / build only — code the change adds or modifies, or pre-existing code it newly reaches, exposes or worsens. Pre-existing holes it merely passes by never fail the change: out-of-scope critical/high findings are raised as a GitHub issue (label `security-quorum`, assigned to the owner) and listed in the report; out-of-scope medium/low are dropped. Those tickets need no owner go-ahead and are never worked inside the plan.

Why: in one session (#462) the quorum found real issues but its suggested fixes (1) passed unconditionally for every guest quote, (2) patched the wrong caller — 0 of 8 entry points covered, (3) would have replaced a working, owner-chosen retry design. Quorum is good at finding, not reliably right about fixing.

## Workers never dump Magento config

tdd-workers (and any agent in a plan run) never run `bin/magento app:config:dump`, `app:config:import`, or `config:set --lock-config` / `--lock-env`. Read `app/etc/env.php` with the Read tool or `php -r`, never by dumping. A dump rewrites `app/etc/config.php` into a full system/scopes/themes export (carrying keys, locking every admin field on deploy) and strips values out of `env.php` — pvcpipesupplies #465 (2026-09-22) nearly committed exactly that. Deterministically enforced by `hooks/magento-config-dump-guard.sh`; this line exists so workers don't burn a turn discovering the block.

## UI work uses the design system (owner directive 2026-11-27)

When a plan creates or changes UI (templates, CSS/Tailwind, components, HTML routes, email templates), it must use the project's design system. See `design-system.md` (in this directory) and the fleet playbook it links.
- **plan-create:** read `.claude/design-system.md` during Discovery. Give every UI task the tokens and components it must use; no task may add raw colours, fonts or sizes. A new page or big visual change links its Claude Design mockup, which the owner picked. If the project has no approved or waived design system, the plan stops and asks the owner; it doesn't invent a look.
- **Enforced** on wired projects by `post-plan-design-system` (post-plan 25: BLOCK without a design system; writes a `## Design system` section into each UI task) and `post-implementation-design-review` (post-implementation 35: `design-token-check.sh` + desktop and phone screenshots, PUSHBACK on raw values or visual drift). Enable both with `/pb-hcf:wire --enable=post-plan-design-system,post-implementation-design-review`, once the project's `.claude/design-system.md` is approved or waived. On the shared fleet target (`~/claude-code-magento-agents/`), every project that uses it needs that file first.

## Open concern — test deferral

The retired wrapper deferred all full-suite test execution to plan-end. HCF default has tdd-worker run the full suite at end of EACH task, and the orchestrator run the full suite again after the post-implementation pipeline. Under parallel worker dispatch, those full-suite runs collide on shared resources (MariaDB rows, Redis cache, OpenSearch indexes, Playwright sessions, `var/` artefacts, search indexers).

**Without the wrapper, this collision is back.** Mitigations available without re-wrapping:
- Scope each project's `.claude/testing.md` test commands to **targeted invocation only** (per-file or per-testsuite), not full-suite. tdd-worker uses what testing.md says.
- Run plan-orchestrate with `--max-parallel 1` if HCF supports the flag (degrades to sequential — slow but safe).
- Author a project-local agent under `.claude/agents/` with `phase: post-implementation` that runs the full suite once — and rely on it instead of tdd-worker's per-task runs (testing.md scoped to targeted only).

The migration intentionally drops the test-deferral feature; revisit if the parallel-collision pattern shows up in practice on a real plan.

## What this rule does NOT do

- Does not modify HCF source files. HCF stays upstream-clean.
- Does not prevent ad-hoc `/hcf:plan-create` use.
- Does not apply to `tdd-worker` invocations spawned directly outside an orchestration. Those still follow worker docs.
- Does not enforce any specific frontmatter enrollment — that's per-project. Just call out that `--enable=codegraph-reviewer` (and `--enable=security-quorum` for security-sensitive projects) is the recommended Magento-project default.

## Origin

- Original mandate (the retired wrapper) added 2026-06-20 after parallel-test conflicts surfaced under HCF default.
- Superseded 2026-06-26 to drop the wrapper. Migration to `pb-hcf:wire`. Per-task gating dropped; per-batch review preserved via pipeline.md slot.
- Updated 2026-06-30 for HCF v2.0.0: pipeline.md retired everywhere; enrollment moved to `.claude/agents/<name>.md` frontmatter via `/pb-hcf:wire --enable=<name>`.

See `~/.claude/projects/-home-lucas/memory/feedback_hcf_plan_orchestrate_overlay.md` and `~/.claude/projects/-home-lucas/memory/project_pb_hcf_intro.md` for the decision arc.
