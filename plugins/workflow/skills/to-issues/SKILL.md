---
name: to-issues
description: Slice a feature into tracer-bullet vertical-slice GitHub issues via gh — each cuts every layer and is demoable alone, published in dependency order so Blocked by refs resolve, labeled for the agent loop and tagged tier:trivial|standard|complex. Works from a PRD issue, a .md spec, or the discussion. Use for "/to-issues", "break the PRD into issues", "slice this".
argument-hint: "[PRD issue number/URL, or .md file path; empty = current discussion]"
model: inherit
allowed-tools: Read, Grep, Glob, Bash, AskUserQuestion
---

Break a feature into **tracer-bullet vertical slices** and file each as a GitHub issue.
Backend is **GitHub Issues via `gh`**.

## Input mode (by `$ARGUMENTS` shape)

- **Number / URL** → **PRD mode**: the arg is a PRD issue — `gh issue view <#> --json body`,
  read-only, **never modify it**. Understand the whole before you cut it.
- **`.md` path** → **file mode**: read and slice that spec.
- **Empty** → **discussion mode**: slice the shared understanding already in context. If it's
  too thin to slice (no `/grill-me` ran, nothing concrete), **stop and tell me to run
  `/grill-me` first** — don't invent slices.
- **Inline prose** → **reject**: tell me to pass a `.md` file or run `/grill-me`, then stop.

**File + discussion are "no-PRD"** — no grounding doc, so they also do steps 1–2. PRD mode
trusts the PRD and starts at step 3.

## Steps

1. **(no-PRD) Ground in the repo** — learn the modules, patterns, and seams slices should reuse
   instead of reinventing. Learn the shape; don't dump files.
2. **(no-PRD) Map the testing seam up front** (`AskUserQuestion`): the **highest sensible level**
   to prove this behavior (e2e > integration > unit — through the outermost stable interface).
   Decide it **before** cutting, so it shapes the slices.
3. **Propose tracer-bullet slices.** Each **cuts all layers** (e.g. UI → API → data) and is
   **demoable on its own** — not "build the schema," but "user can do X end-to-end, minimally."
   Prefer **many thin AFK-able slices** over a few fat ones, except where **Split or keep
   whole** (below) says otherwise. Per slice: its **dependencies** (which slices land first) and
   whether it needs a **human** (a design call, a secret, an external account, a judgement, or a
   device / GPU / prod scale to verify) → mark it **HITL**.
   - **Name each slice's central mechanism** — its piece of the PRD's central mechanism (step 4
     of `/to-prd`; in PRD mode, its `## Testing Decisions`): the load-bearing behavior the slice
     exists to prove. If the PRD has no Testing Decisions (a design or infra decision), derive the
     central mechanism from its Success checklist — the outermost real outcome a checked item
     proves — and confirm it in the step-4 quiz. A tracer is allowed to be *thin*, but it must
     build that mechanism **real**, never a mock of it — a mock of the central mechanism makes
     the slice's acceptance criterion vacuous (see
     [anti-mock-drift](../../../../docs/anti-mock-drift.md)). Pure-logic slices that touch no
     external system have `none — pure logic`.
   - **Mark the gate slice.** The final slice that exercises the *whole* central mechanism
     end-to-end is the **e2e-gate** — usually also HITL. It must not ship until all deferred
     mock-debt is paid (the orchestrator enforces this).
   - **Give each slice a complexity tier** — `trivial` / `standard` / `complex` — by
     **[`classify-task`'s rubric](../classify-task/SKILL.md) (its Step 3 — read it)**: ground it
     in the exploration you have **already** done (steps 1–2, or in PRD mode the PRD plus the
     repo reading that shaped the cut), and spend **no extra Explore agents** on it. **When unsure → standard.** The tier routes the slice's
     models in `/orchestrate` and ships as a **label** (step 5) so it is visible and editable.
   - **Routable?** (the rubric's gate) A slice that fails it — needs-spec, a spike, too big for
     one context — is fixed or asked about first; never file it `ready-for-agent`.
   - **How you write the issue can lower its tier** — cheaper than any opus run: pin the decision
     (in the PRD); put the check into the acceptance criteria (an equivalence test, a spy shim,
     "plan shows 0 destroys"); make a miss loud (rename instead of silently changing semantics,
     default-off flags); list the call sites.
   - **Split or keep whole.** A chain of **≤ ~3 tightly coupled slices touching the same area**
     becomes **one complex issue**; otherwise split. A **complex core** with mechanical edges is
     one complex slice plus cheap slices after it. **Migrations** take one of three shapes:
     - **one or two complex issues** when the convention doesn't exist yet, slices can't be
       verified alone, each site needs judgment, and it fits one context;
     - **Pioneer then fan-out** (bigger than one context): one complex issue converts a few
       representative cases and leaves a reference diff + a short pattern doc (ideally a lint
       rule); standard/trivial slices, each `Blocked by` the pioneer, do the rest;
     - **standard slices, no pioneer** when an external check already forces consistency
       (deprecation warnings as errors, a framework codemod, the compiler).
4. **Quiz me until approved** (`AskUserQuestion`): granularity, slice boundaries, dependency
   edges, HITL marks. Show the proposed slices as a **quiz table** — slice → central mechanism →
   dependencies → HITL? → **tier** — so a wrong tier is as correctable as a wrong boundary.
   Iterate until I approve. **Create no issue before approval.**
5. **Publish in dependency order** — blocker slices **first**, so their real `#N` exist when you
   write a dependent's `## Blocked by`. Each body uses this template **verbatim**:
   ```
   ## What to build
   <the slice, at the behavior level>
   ## Central mechanism
   <the real interface/behavior this slice must exercise — OR — none - pure logic>
   ## Acceptance criteria
   - [ ] <demoable, checkable outcome>
   ## Blocked by
   <bare #N refs, one per line — OR — None - can start immediately>
   ```
   Ensure labels exist (ignore "already exists"):
   `gh label create ready-for-agent 2>/dev/null || true`,
   `gh label create hitl 2>/dev/null || true`,
   `gh label create e2e-gate --description "final slice; ships only when mock-debt is zero" 2>/dev/null || true`,
   `gh label create mock-debt --description "central mechanism mocked; wire it real" 2>/dev/null || true`,
   and the three **tier** labels the agent loop routes on:
   `gh label create tier:trivial --description "complexity tier: trivial" 2>/dev/null || true`,
   `gh label create tier:standard --description "complexity tier: standard" 2>/dev/null || true`,
   `gh label create tier:complex --description "complexity tier: complex" 2>/dev/null || true`.
   Label **every** slice `ready-for-agent` **and its step-3 tier** (`tier:<trivial|standard|complex>`
   — exactly one per slice); **also** add `hitl` to slices that need a human
   (`/orchestrate` skips `hitl`), and **`e2e-gate`** to the final whole-feature end-to-end slice
   (the orchestrator holds it not-ready until every open `mock-debt` issue is closed). Create with
   a temp body file:
   `gh issue create --title "<title>" --label ready-for-agent --label tier:<t> [--label hitl] [--label e2e-gate] --body-file <tmp>`.
   **PRD mode only:** also put `Part of #<prd>` in each slice body, without touching the PRD.
   No-PRD modes have no parent — omit it.
6. **(no-PRD) File the testing-seam issue last** — a minimal issue stating the step-2 seam (what
   to test, at what level) for me to set up myself. It's the **e2e-gate**: labels `ready-for-agent`,
   `hitl`, **and** `e2e-gate`; its `## Blocked by` lists **every** functional slice, so it surfaces
   only after the feature is built — and the orchestrator additionally holds it until mock-debt is zero.
7. **Report a table:** slice `#` → title → `Blocked by` → tier → labels. Then confirm every `#N` in
   a `Blocked by` resolves to a real issue you created — no dangling refs, and every slice carries
   exactly one `tier:*` label.
