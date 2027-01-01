---
name: classify-task
description: Classify one task or issue into a complexity tier — trivial, standard, or complex — and emit that tier plus a rationale. Interactively it grounds the call by fanning out 1–3 Explore subagents over the touched codebase areas, then asks you to confirm or override; batch mode (--no-confirm) is one pass over the issue and its PRD. Use for "/classify-task <issue#|brief>", "classify this task".
argument-hint: "[issue# | task brief text] [--no-confirm]"
effort: high
allowed-tools: Read, Grep, Glob, Bash, Agent, AskUserQuestion
---

Classify one task into a complexity **tier** — trivial, standard, or complex — and emit that
tier plus a short rationale. You run on the **main thread** because only the main thread can
spawn the Explore subagents that ground an interactive call. You are **read-only** apart from
`gh issue view`: you inspect, classify, and emit a contract — you never edit.

`/orchestrate` invokes this to pick or backfill an issue's tier; you can also be invoked
directly (`/classify-task <issue#|brief>`). The **output contract** at the bottom is
load-bearing — callers parse it — so emit it verbatim.

## Roster

The tier is a routing label; `/orchestrate` owns the models each tier runs on.

## Step 1 — resolve the brief

Strip a trailing `--no-confirm` flag first (**batch mode** — see Step 4); the rest of
`$ARGUMENTS` is the brief.

- A leading integer (`12`, `#12`) in `$ARGUMENTS` → **issue mode**:
  `gh issue view <N> --json title,body,labels`. The title + body is the brief; labels are
  context. If the body says `Part of #M`, also read the PRD: `gh issue view <M> --json body`.
- Otherwise `$ARGUMENTS` **is** the brief (callers pass a distilled brief, not the raw
  conversation).
- Empty `$ARGUMENTS` → ask the user for the task before classifying.

## Step 2 — ground the call

**Batch mode:** a single pass over the issue + its PRD (`Part of #M`) — **no Explore fan-out**.

Interactive: decide the count yourself from the brief:
- **1** `Explore` agent when the work is **clearly scoped** to a single area.
- **2–3** `Explore` agents when the brief spans multiple **distinct** components or its scope
  is ambiguous — one per area, spawned in parallel.

Spawn **Explore** agents with the `Agent` tool, `model: "sonnet"`, with targeted prompts (the
area to map, the contracts it touches, the brief's intent). Each returns the relevant files, the
contracts / data shapes the change touches, their downstream consumers, whether a **loud check**
covers the area (tests, compiler, linter), whether a **reference implementation** exists, and
whether it touches auth/secrets or concurrency.

## Step 3 — classify

Escalation only catches **loud** misses (failing tests, compile errors, a bug visible in the
diff). So tier by **how a miss would show up**, not by size or difficulty: hard-but-loud work
starts low and escalates; easy-looking-but-silent work starts high.

**0. Routable?** If not, start the rationale with `not routable: <which>` (still emit a tier):
- Pass/fail can't be stated from the issue + PRD → **needs-spec** (the caller asks for a spec).
- The deliverable is no diff (an investigation) → **spike** (the caller asks).
- It doesn't fit one context (≳ 50 edited files) → **split first** (the caller splits).
- Verifying it needs a device, GPU, prod scale or credentials → **hitl** (the caller labels it).

You only report these; you never edit the issue or prompt in batch mode.

**1. complex** if any holds:
1. **Wide and needs one design** — a new convention/invariant across ≳ 3 modules whose slices
   can't be verified alone (migrations, big refactors, cross-cutting features). Wide-but-mechanical
   (renames, codemods) is not this.
2. **Security-sensitive** — auth, secrets/credentials, sandboxing, adversarial input.
3. **Concurrency or ordering** correctness — races, retries/idempotency, protocol state.
4. **Unknown root cause** — perf regressions, CI-only flakes, wrong metrics.
5. A **public contract is designed here** (API, error model, wire format, schema), not applied
   from a pinned spec; or an irreversible / multi-phase data rollout.

Exemption: if the issue/PRD already **pins the decision** and the repo has a reference
implementation, it is standard. Locally hard design is standard too — its builder plans first.

**2. trivial** if all hold: the change set is spelled out (by the issue, a named sibling, or a
mechanical tool); no decisions and no contract, schema, auth or consumer of the changed thing;
it changes no runtime behavior of a schedule, session, security or platform setting (a one-line
cron move or a cookie flag is not trivial); a **loud check** exists (a test, the compiler, the
linter).

**3. Otherwise standard.** **When unsure → standard** — escalation recovers most under-tiering.

**Traps** (look decisive, are not): line or file count (an 85-file mechanical rename is trivial;
a one-line `ON DELETE CASCADE` is complex); keywords alone ("auth", "migration", "perf" — a
pinned design or a loud oracle keeps it standard); caller count when a compiler checks the
callers; "new feature" ≠ new design. Implementation pitfalls (bash portability, a format another
file reads, a silent overwrite) are **builder checklist** items, not tier bumps.

Produce a tier plus a **1–3 sentence rationale** naming the rubric item that decided it.

## Step 4 — confirm / override

**Batch mode (`--no-confirm`):** **skip this step** — emit the Step-5 contract directly,
with no `AskUserQuestion`. The batch caller is **`/orchestrate`'s launch-time tier backfill**
(the `missing-tier:` row): it invokes you once per scoped issue that carries no `tier:*` label, **auto-accepts**
the tier and writes it back as a label. That run is autonomous past its launch gate, so a
per-issue confirm here would stall it — never prompt in batch mode.

Otherwise, show the user the tier and the rationale, then `AskUserQuestion`:
**trivial** / **standard** / **complex** / **proceed** (accept the classification). An
**override** swaps to that tier.

## Step 5 — output contract

Emit exactly these two lines (the confirmed tier plus its rationale):

```
tier=trivial|standard|complex
rationale=<one to three sentences>
```

When the routability gate fails, the rationale **must** start with
`not routable: <needs-spec|spike|split first|hitl>` — `/orchestrate` refuses to label it.

The tier is the whole contract — this skill never emits a model, effort, or backend.
