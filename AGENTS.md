## StevensED handoff

Before continuing an existing task, read the latest entry for this repository in the pinned **StevensED engineering handoffs** issue in the private StevensED suite repository. Check its commit against the current branch and open pull requests. When handing work over, append what changed, why, the exact revision, verification results, release status, and the next action. Link to the owning PR or deployment. Keep the shared timeline in the private repository.

## UI/UX Build Pipeline

Follow this exact 5-step sequence for all UI/UX tasks. Do **not** use `taste-skill` or `frontend-design`—`cook` owns all visual generation and layout craft.

### 1. Seed (`ui-ux-pro-max`) — New Projects Only
- **Condition:** Run only if `DESIGN.md` does not yet exist in the repository.
- **Action:** Use `ui-ux-pro-max` to establish the initial color palette, typography scale, spacing tokens, and domain UX rules before writing layout code.

### 2. Build (`cook` Full Loop)
- **Action:** Run the full `/cook` workflow to generate the UI and iterate visually until layout, hierarchy, aesthetics, and copy hit target quality (respecting `DESIGN.md` if present).
- Ensure `cook/BRIEF.md` explicitly includes rubrics for **visuals/aesthetics**, **layout/responsiveness**, and **wording/microcopy** (clarity, hierarchy, tone, no placeholder or awkward AI filler text).

### 3. Animate (`emil-kowalski` Motion Skill)
- **Action:** Once the static layout is locked, apply Emil Kowalski's animation principles to interactive states, spring physics, easing curves, modals, drawers, and transitions.
- **Rule:** Do not alter static layout structure or typography during this step.

### 4. Harden & Lock (`impeccable`)
- **Action:** Run Impeccable's `/audit` followed by `/polish` to resolve accessibility, contrast, alignment, and edge-case bugs without redesigning the screen.
- **Persistence:** If `DESIGN.md` does not exist yet, run `/impeccable init` to lock the finalized design tokens into `DESIGN.md` for all future screens.

### 5. Final Verification Gate (Read-Only `cook` Independent Critics)
- **Render:** Capture desktop (`1440px`) and mobile (`390px`) stills of the finished UI and generate side-by-side comparison sheets (`scripts/side-by-side.mjs` against `cook/refs/` and/or `DESIGN.md`).
- **Independent Blind Scoring (`references/loop-and-critics.md`):**
  - Spawn **fresh-context critic subagents** with **zero prior conversation history**.
  - Pass them **only** the rendered side-by-side images, extracted visible UI copy/text, and the `cook/BRIEF.md` rubric.
  - **Self-scores by the main build agent do not count.**
  - Critics must independently score three pillars:
    1. **Visuals & Craft** (contrast, token adherence to `DESIGN.md`, visual hierarchy, polish)
    2. **Layout & Responsiveness** (desktop + mobile alignment, spacing, zero overflow/clipping/overlap)
    3. **Wording & Microcopy** (headline clarity, button/label precision, scannability, zero truncated or generic AI copy)

### Standing StevensED rules that still apply (not part of the pipeline text above)
- The pipeline is Alec's instruction of December 24, 2026, and replaces earlier ones that named the taste or frontend-design skills.
- Step 3 uses the installed skill named `emil-design-eng` (emilkowalski/skills, 82d613b2, scanned SAFE December 24, 2026). It says to skip motion on things used many times a day and to respect reduced-motion settings; follow that in staff tools.
- The SIS keeps its Ellucian look. Record that look in `DESIGN.md`; do not reseed or restyle it. An app that already has an approved look is documented the same way, not redesigned.
- Text in the interface is US English, Chicago Manual of Style, serial comma, sentence case, no em dashes, no AI-typical phrasing, and never shows internal operations, setting names, or file paths.
- Critics are mostly Sonnet. The bar is a critic median of 9 out of 10 on each pillar.
