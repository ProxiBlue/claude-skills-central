---
paths:
  - "**/*.css"
  - "**/*.scss"
  - "**/*.less"
  - "**/*.phtml"
  - "**/*.html.twig"
  - "**/*.jinja*"
  - "**/templates/**/*.html"
  - "**/static/**/*.html"
  - "**/*.tsx"
  - "**/*.jsx"
  - "**/*.vue"
  - "**/*.svelte"
  - "**/tailwind.config.*"
  - ".claude/design-system.md"
---

# Design system: every UI change uses the project's design system

Owner directive (Lucas, 2026-11-27). This applies to any page, template, component, CSS/Tailwind, email template or other visual UI work, in every project. Per-project setup is in the fleet design-system playbook: https://claude.ai/artifact/R5RUBfFFJ7DLvEPFvCg8s3

1. **Read `.claude/design-system.md` first.** It names the Design System artifact (Claude Design), the tokens file, the fonts, the components, the key pages and the screenshot sizes.
   - **Missing or `draft`:** the project has no design system yet, so don't invent a look.
     - A small fix in an existing style: match the surrounding code and say "no design system yet" in your reply.
     - A new page, a new component or a restyle: stop and tell the owner the project needs its design system first (playbook steps 1-5).
   - **`waived`:** match the surrounding styles, and add no new raw values.
2. **Use only the design system's tokens and components.** Add no hard-coded colour, font family, font size, spacing, radius or shadow. If you need one that doesn't exist, propose adding it to the design system (the artifact and the tokens file) and get the owner's OK before using it.
3. **Design first for a new page or a big visual change.** Make a Design artifact (Claude Design: the Artifact tool, "Design" type) with the project's design system, with a desktop (1440) and a phone (390) artboard. The owner picks one, then you build. Link the design in the plan or ticket.
4. **Use the `frontend-design` skill** for direction, within the design system's limits. Where they conflict, the design system wins.
5. **Before you call it done:**
   - Screenshot every changed page at 1440x900 and 390x844 (Playwright, or the panel browser `look.mjs`), and look at the screenshots.
   - Check against the design: no sideways scroll on a phone, contrast at least AA, visible focus, tap targets at least 44 px.
   - Run pb-hcf `scripts/design-token-check.sh` (in containers: `/var/www/html/.claude/plugins-seed/marketplaces/pb-hcf/scripts/design-token-check.sh`). It must report no new raw values.
6. **HCF plans:** `plan-create` puts the tokens and components into each UI task. Wired projects enforce this with `post-plan-design-system` (the plan gate: it blocks UI plans with no approved or waived design system) and `post-implementation-design-review` (the token check plus screenshots).
