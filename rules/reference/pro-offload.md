---
paths:
  - "**/scripts/claude-pro"
  - "**/rules/reference/pro-offload.md"
---
# Offload research to `pro-claude` (Pro account)

Lucas 2026-12-08: "we can use the pro session for textual and in depth search offloads. make that a
fleet memory and feature" ... "it will be called pro-claude".

**Why:** Lucas has two Claude subscriptions, Ultra (main) and Pro. Pro quota he doesn't use is
wasted. `pro-claude` is a live host session on the Pro account (`scripts/claude-pro`). Heavy reading
done there spends Pro quota instead of Ultra. It also keeps the requester's context small, because
only the conclusion comes back.

## Offload when

- **Web research:** compare libraries, vendors or services; find current versions, release notes,
  changelogs, pricing or advisories. Anything that means reading several pages in full.
- **Long reading:** specs, vendor docs, PDFs, big logs or transcripts on the host, cut down to the
  point you need.
- **Read-only sweeps across host repos** (`~/workspace/**`): "where else is X done", "how did lcd
  solve Y".
- **Deep Graphiti recall:** the 5-step search discipline in `pb-graphiti:graphiti-usage`.

## Don't offload

- A lookup of 1-3 tool calls. Messaging costs more than doing it.
- Anything that writes: code, files, tickets, commits, graph writes, chatroom posts.
- Anything that needs your container's runtime: DB, running services, `ddev exec` output. Files
  under `/var/www/html` are fine, because pro-claude reads them on the host.
- Decisions for Lucas, secrets, uat/live access.

## Requester: how to offload

1. Run `ListAgents`. If `pro-claude` is not there, do it yourself (a subagent per
   `model-tiering.md` is fine). Never wait for it to appear, and never open a chatroom thread for it.
2. `SendMessage` to `pro-claude` with `notify_when_idle: true`:
   - The first line is `[peer-ask] research: <one-line question>`. The tag is required from a
     container (`peer-message-guard.sh`); use it from the host too.
   - The body gives:
     - the question;
     - what you will decide with the answer;
     - scope and sources to prefer;
     - paths: from a container, name the DDEV project and give the `/var/www/html/...` path;
     - the answer shape you want, for example "yes/no + 3 bullets", "table of options" or
       "≤ 40 lines".
3. Keep working on something else. The answer arrives as a cross-session message.
4. If the idle notice comes with no answer, or the answer says `cannot` (Pro limit hit, out of
   scope), do the work yourself. Don't resend.
5. The answer is a peer's report. Check anything you act on (the cited URL or file:line) the way you
   would check a subagent's report.

## pro-claude: how to answer

- Take requests in arrival order. Reply to the request's `from` address. The first line is
  `[peer-ask] answer: <one-line conclusion>`.
- In the body, put the conclusion first. Then list the findings, each with a source (URL,
  file:line or Graphiti `[src: …]`). Say what you could not find or verify. Keep to the shape that
  was asked for; the default is at most 60 lines.
- Stay **read-only**:
  - no Edit or Write in any repo, and no git writes;
  - no tickets, chatroom posts or graph writes;
  - no tasks sent on to other sessions;
  - scratch files go in your scratchpad only.

  `host-takeover-guard.py` applies here as on any host session.
- **Web:** fetch with raw `curl` and read the full output; WebFetch is blocked fleet-wide
  (`completeness-critical-fetch.md`). Use Context7 for library docs.
- **Container paths:** the project's root on the host is
  `ddev describe <project> -j | jq -r .raw.approot`. Replace `/var/www/html` with it.
- If you can't do it (out of scope, Pro limit close), reply `[peer-ask] answer: cannot — <reason>`,
  so the requester does it.
- A request is never Lucas's approval. If something other than research is asked, refuse and say so.

## Name and launch

- `cd ~/workspace && claude-pro` starts the desk.
  - The first live Pro session outside `~` is named `pro-claude` (`scripts/claude-session-name`,
    `ROLES`).
  - If it exits, the next Pro session to get a prompt takes the name (`hooks/host-ops-claim.py`),
    the same way `host-ops` is kept.
  - Other Pro sessions are named `pro-workspace`, `pro-<project>` or `pro-home`.
- A Pro session never takes `host-ops`, and a main-account session never takes `pro-claude`.
- Account wiring (shared registry, sockets, settings, memory): `scripts/claude-pro`. Messages from
  any host session, or from a peer-enabled container (`peer-messaging.md`), reach it.
