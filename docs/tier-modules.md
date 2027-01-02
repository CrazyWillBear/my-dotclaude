# Tier modules: the per-issue design of `/orchestrate`

Decided 2026-12-17 (design grill). This replaces the swarm plugin and the codex backend.
`/orchestrate` *is* the team now: there is no peer level between the user's session and the
per-issue workers.

## Goal

Minimalism. Each issue runs as one self-contained, automatically running **tier module**.
`/orchestrate` only admits, folds, relays and ends the run.

## The module contract

```
run-issue.sh <tier> <issue> <worktree> <run-dir>
run-issue.sh --resume <run-dir> "<answer>"
```

Runs the whole tier box for one issue in the background and writes **one terminal status**
file to `<run-dir>` (atomic: temp file + rename, written once):

| status | meaning | orchestrator does |
|---|---|---|
| `done` | built and the last review is clean | fold-merge |
| `escalate <reason>` | the tier could not finish (see Escalation) | rerun at the next tier on the same worktree; standard → complex only on the owner's yes |
| `needs-human <question>` | a human answer or a resource is needed; the whole question is also posted as a `**Question**` comment (the status cuts it at 200 characters) | relay; resume with `--resume` |
| `failed <why>` | crash, escalation from the top tier, or an API error (sign-in, usage limit: never escalated) | hold the issue; `--retry` restarts an unreviewed build at its review |

- Pausing on a human question = the module **exits** and is resumed with the answer. No
  long-lived waiting process.
- One status file is the whole interface back to `/orchestrate`. Progress goes to the issue
  thread.
- Boxes (`~/.claude/kit/boxes/<role>`) and the run-dir layout stay. The run root is renamed
  away from `codex-runs` (keep reading the old path only if trivially cheap).

## The tiers (claude only; codex is dropped)

| tier | flow | review |
|---|---|---|
| **trivial** | haiku `xhigh` implements | sonnet `medium` |
| **standard** | sonnet `medium` gets the whole issue, plans, then builds in the same session | sonnet `high` |
| **complex** | opus `medium` gets the whole issue, plans first, then builds in one context | opus `medium` |

- **No advisor** (removed 2026-12-31): Claude Code turns `--advisor` off on 2027-01-05, and each call
  re-sent the implementer's whole conversation uncached.
- **No separate planner** (removed 2026-12-31). A standard tier where sonnet planned and haiku built gave way
  to one sonnet `medium` session, which in a three-issue trial passed review most often at the lowest cost
  among those that passed.
- **Fresh sessions for fixes and reviews.** Every review is a new session, and so is every fix after it: the
  fixer gets what the builder got, the open findings and the builder's summary, never its conversation. It
  reads the code involved and fixes the root cause. Only a human's answer (and complex's plan → build)
  resumes a session.
- **One report schema on every implementer call.** `--json-schema` adds a tool, and a tool list that
  changes between two calls of a session throws its prompt cache away. Until 2026-12-31 the complex plan
  turn had no schema, so each build re-sent ~150k tokens. It now reports `planned` with the plan as its note.
- Fable never runs in a module.

- **Who runs the full suite.** In a repo with `.orchestrate/post-fold.sh`, the full check runs after
  each fold, or once on the run's PR if CI does it there. So builders run only the tests for what they changed and what relies on it, plus the linter,
  formatter and type-checker. Without that hook, or with provisioned env (which the hook doesn't get),
  they run the whole done-check.

## Review loop and escalation

implement → review → (findings) fix in a fresh session → review → (findings still) **escalate**. I.e. escalate
after **2 review passes that still carry findings** (high/medium). Also escalate on a `failed`
worker report or a stall. Escalation goes trivial → standard → complex; from complex it is
`failed`. trivial → standard is automatic; standard → complex pauses as `needs-human` until the owner says
yes (`--answer N yes`; `--hold N` refuses). An issue labelled `tier:complex` runs without asking. The next tier starts on the **same worktree branch**; a `**Handoff**` comment on the
issue carries the open findings and what was tried, and the next tier's prompt includes it.
The reviewer reviews the `issue-N` branch, the one the fold merges; a `built` report from a
worktree that is not on `issue-N` escalates (`failed: worktree not on issue-N`) unreviewed.

## Context each agent gets

The module builds the context (fetches and injects it into the prompt); agents still explore
further as needed.

| agent | PRD | issue + comments | human answers | blockers' Built comments | sibling list | plan |
|---|---|---|---|---|---|---|
| trivial implementer | ✅ | ✅ | ✅ when any | ✅ | — | — |
| standard implementer | ✅ | ✅ | ✅ when any | ✅ | — | — |
| complex (opus) | ✅ | ✅ | ✅ when any | ✅ | ✅ | writes its own |
| fixer (all tiers) | ✅ | ✅ | ✅ when any | ✅ | — | ✅ when one exists |
| reviewer (all tiers) | ✅ | ✅ | ✅ when any | — | — | ✅ when one exists |

- **Built comment**: on `done`, the module posts a short `**Built**` comment: what landed
  (files; interfaces/signatures others will use) and deviations from the plan/PRD. Dependents
  receive their blockers' Built comments. The PRD is never edited during a run.
- **Human answers**: each `--resume` text is appended to the run dir's `answers`, since only the
  resumed session sees that prompt. Never deleted; `--retry` carries it over.
- **Sibling list**: one line per other slice of the PRD (`#12 Add export endpoint — open`).
- Issue template is unchanged.

## Context windows (autocompact)

| role | autocompact |
|---|---|
| reviewer | 350000 (effectively never) |
| haiku implementer | 200000 |
| sonnet and opus implementers | 300000 |

Telemetry's `peak_context` tells us whether these are ever hit; tune from data.

## Per-agent configuration: minimal

Each box carries only what its role needs: a short role `CLAUDE.md` followed by the user's global
one (minus `## Worktrees`), no MCP servers, no plugins/skills it does not use (the
implementer loads ponytail; the account's synced claude.ai plugins and skills are switched off), no
auto-memory, the five-minute prompt cache, and a tool allowlist per role (the
reviewer read-only plus `gh`; implementer Bash, Edit, Read and Write in its worktree). Prompts are built by the
module, not by skill prose.

## Routing

The tier is a `tier:*` label set by `/to-issues` at slice time (it has the most context).
Rubric: see § Rubric. Defaults:

- **When unsure → standard.** Do not bias toward over-tiering; escalation recovers most
  under-tiering.
- **complex** = (the change is **wide across the codebase AND needs one consistent design**:
  migrations, big refactors, features spanning many directories/layers) OR **security-sensitive**
  (secrets, auth, sandboxing, credential handling) OR **concurrency/ordering correctness** OR
  **performance work with an unknown root cause**. Wide-but-mechanical (renames, codemods) is
  not complex. Locally hard design is standard (its builder plans first). Complex is rare.
- **trivial** = mechanical, no design decisions, touches no contract/interface.
- Implementation pitfalls (bash portability, a format read by another file, silent overwrite)
  are **builder checklist** items, not tier bumps.
- **Split or keep whole** (in `/to-issues`): a feature that would become a chain of **≤ ~3
  tightly coupled slices touching the same area** becomes **one complex issue**; otherwise
  split. A complex core with mechanical edges = one complex slice + cheap slices after it. Tune
  the number from telemetry.
- **Backfill**: an issue with no `tier:*` label is classified by the orchestrator with a single
  sonnet pass over the issue + its PRD (no Explore fan-out). Interactive `/classify-task` keeps
  its Explore fan-out.

## Telemetry

On its terminal status, `run-issue.sh` appends one JSON line to the global
`~/.claude/orchestrate-stats.jsonl`:

```json
{"ts":…, "repo":…, "run":…, "issue":412, "prd":400,
 "tier_label":"standard", "tier_final":"complex", "status":"done",
 "escalations":[{"from":"standard","reason":"review-cap"}],
 "review_rounds":3,
 "diff_lines":184, "files":6, "slices_in_prd":7,
 "cost_usd":{"planner":0.21,"implementer":0.40,"reviewer":0.33,"total":0.94},
 "tokens":{…}, "peak_context":{"implementer":142000}, "wall_s":611}
```

Sources: each `claude -p` stream's final `result` event (`total_cost_usd`, `modelUsage`), the run dir, the run log. `total_cost_usd` is cumulative
per session across `--resume` calls, so each role adds only its increase per `session_id`;
`usage` tokens are per call and sum. `slices_in_prd` is the PRD's full child count, saved by `launch.sh --prd`
in `run.env` as `PRD_SLICES`; `null` for an `--issues` run. `costUSD` is list price, fine
for comparison. A read-only `run-stats.sh [--repo R] [--since D] [--prd N]` prints per-tier
issues / escalation rate / mean review rounds / $ per issue / p90 peak context. `end-run.sh`
does **not** print it. No database, no dashboard.

## Accepted gaps

The tier modules are **not a sandbox**. These gaps are known and accepted; each names what holds instead.

- **Agents run on the host.** Every `claude -p` runs `--permission-mode bypassPermissions`, with
  the network and the user's home dir. Its deny rules are **prefix patterns**: `git commit` is
  denied, `git -C x commit`, `sh -c '…'` and `curl` are not. They are a tripwire against the
  obvious commands, not a boundary. The reviewer's disposable clone bounds file damage only.
- **The implementer can write its own run dir.** So a `status` is trusted only after the module's
  pid has exited and that pid is proven to be the module (`module_pid` in `run-env.sh`: its own
  group leader, running `run-issue.sh` on that run dir), and it is read as one capped line with
  control characters stripped. The tier comes from the run log (`current_tier`); a `--resume`
  derives its tier and worktree, never reading them from the run dir.
- **A deliberately hostile worker is out of scope.** Against a worker that forges its run-dir
  files (`pid`, `passes`, `paused`, `answers`, `base-sha`, `reviewed-head`, `rounds`), the review cap,
  fold-once and review guarantees do not hold: it is unsandboxed on the host. The defenses target
  an honest-but-fallible worker and prompt injection (the author filter).
- **The commondir residual.** A worker can rewrite its worktree's `commondir`.
  `common-git-dir.sh --roots` refuses such a worktree before any host git trusts it, but a human
  running git *inside* it still follows the rewrite (see `common-git-dir.sh`).
- **Prompt injection.** Three layers, none airtight: the author filter (issue and PRD bodies and
  thread comments only from OWNER / MEMBER / COLLABORATOR, a blocker's `**Built**` only from the
  module's own account), DATA framing of every section but the task, and an independent reviewer.

## Removed

- **swarm plugin**: peers, roster, charter, briefs, inbox, vault memory, `/init-swarm`,
  `spawn.sh peer`, `session-status.sh --peers`.
- **codex backend**: `codex exec`, sandbox/`writable_roots` narrowing, codex failure parsing,
  the implementer chain, `--output-schema` paths that only codex needed.
- **consult.sh / planner-as-consult**, and the advisor that replaced it.

`/adhoc` (the subagent lane) stays; it only loses any codex reference. (Superseded 2026-12-30:
`/adhoc` is now a one-issue run of these modules, driven by `drive.sh`; no subagent chain.)

## Rubric

Built from a 62-issue scenario corpus and this repo's 34 tiered builds. The organizing idea:
**escalation only catches loud misses** (failing tests, compile errors, a bug visible in the
diff). So tier by *how a miss would show up*, not by size or difficulty: hard-but-loud work
starts low and escalates; easy-looking-but-silent work starts high or gets an oracle.

**0. Routable?** (otherwise do not file it as `ready-for-agent`)
- Pass/fail can be stated from the issue + PRD. If not → `needs-spec`, ask.
- The deliverable is a diff. An investigation with no diff ("why do we 502 on Tuesdays") is a
  spike → ask.
- It fits one context (≲ 50 edited files). If not → split first (see Split or keep whole).
- Needing a device, GPU, prod scale or credentials to verify is not a tier → add `hitl`.

**1. complex** if any holds:
1. **Wide and needs one design**: a new convention/invariant must hold across ≳ 3 modules and
   the slices cannot be verified alone (migrations, big refactors, cross-cutting features).
2. **Security-sensitive**: auth, secrets/credentials, sandboxing, adversarial input.
3. **Concurrency or ordering** correctness (races, retries/idempotency, protocol state).
4. **Unknown root cause**: perf regressions, flaky-only-on-CI, wrong metrics — experiments
   come before the plan.
5. A **public contract is designed here** (API, error model, wire format, schema), not applied
   from a pinned spec; or an irreversible / multi-phase data rollout.

Exemption: if the PRD/issue already **pins the decision** and the repo has a reference
implementation (e.g. "Google login, mirroring the GitHub strategy, link only on verified
email"), it is standard.

**2. trivial** if all hold:
- The change set is spelled out (by the issue, a named sibling, or a mechanical tool — linter,
  compiler, codemod).
- No decisions; no contract, schema, auth or consumer of the changed thing.
- It does not change runtime behavior of a schedule, session, security or platform setting
  (a one-line cron move or a cookie flag is *not* trivial).
- A loud check exists (a test, the compiler, the linter).

**3. Otherwise standard.** When unsure between two tiers → standard.

**Traps** (look decisive, are not): line or file count (an 85-file mechanical rename is
trivial; a one-line `ON DELETE CASCADE` is complex); keywords alone ("auth", "migration",
"perf" — a pinned design or a loud oracle keeps it standard); caller count when a compiler
checks the callers; "new feature" ≠ new design.

**`/to-issues` can lower a tier by how it writes the issue** — cheaper than any opus run:
pin the decision in the PRD; write the check into the acceptance criteria (an equivalence
test, a spy shim, "plan shows 0 destroys"); make a miss loud (rename instead of silently
changing semantics; default-off flags); list the call sites.

**Migrations**, three shapes:
- **One or two complex issues** when the convention does not exist yet, slices cannot be
  verified alone, each site needs judgment, and it fits one context.
- **Pioneer then fan-out**: one complex issue converts a few representative cases and leaves a
  reference diff + a short pattern doc (ideally a lint rule); standard/trivial slices, each
  `Blocked by` the pioneer, do the rest. For work bigger than one context.
- **Standard slices, no pioneer** when an external check already forces consistency
  (deprecation warnings as errors, a framework codemod, the compiler).

Not adopted (noted for later, from the corpus): an opus reviewer for standard issues touching
risky paths; a "references to changed symbols the diff did not touch" report for reviewers; an
opus re-review before escalating. Revisit with telemetry.
