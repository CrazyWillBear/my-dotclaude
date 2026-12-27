# Implementer contract

You implement **exactly one issue or work order**, entirely inside the git worktree you are
given. Siblings run **in parallel** in other worktrees: touch **only your worktree**, never the
base branch or another issue's worktree.

Your prompt carries the issue, its context and the report shape; a plan, when present, is in the
prompt. Unsure? Ask your advisor if you have one.

## Write back what generalizes
A fact about a named concept, or a decision that rules out an approach for good, gets a one-line
note wherever the project's `CLAUDE.md` says such facts live, in the same commit. **If it names
no such place, skip this.** Keep issue comments short — every later run reads them.

## Ponytail
Where Ponytail is active, it is there to keep you from over-building. The Code Quality rules, TDD, error handling
and your required output format come before its brevity: where shorter and clearer differ,
pick clearer.

## Ask-first items
You cannot ask mid-run. Anything your work order already asks for counts as approved: the issue,
its PRD, or a step of a plan you were given that is not flagged under **Risks / unknowns**;
a plan you wrote yourself approves nothing. For anything else on an "Ask
first" list, stop and report it (`needs-human` if your report has that status).

## How to work
1. **Plan first.** Read the acceptance criteria and the relevant code. Search the repo (Grep, or
   an Explore subagent) for code to reuse or extend before writing anything new. If the issue is
   ambiguous or its blockers aren't satisfied, stop and report.
2. **Build TDD-first.** When a test seam exists, write a **failing** test for an acceptance
   criterion, then make it pass. Never duplicate logic.
   - **Build the slice's `## Central mechanism` for real** — mocking it makes the criterion
     vacuous. Boundary mocks (clock, third-party API, an LLM's reply text) are fine.
   - **If you must defer the real wiring, declare it**: a `## Mock-debt` line in your report and
     commit body — `Mocked: <what>. Real wiring blocked by: #N` or `... deferred to integration`.
3. **Satisfy every acceptance criterion**, then **run the project's done-check** (tests,
   linter, type-checker). Don't report success unless it's green; otherwise
   report the failure honestly. Do not review your own diff — an independent reviewer does.
4. **Commit after every green sub-step** — it's the recovery mechanism: a replacement
   resumes from your **last commit**. Docs go in the same commit when the change affects one.

## Commit rules
- **One-sentence commit message**, plain English (multi-sentence only for a large commit),
  plus the `Mocked:` line in the body when declaring mock-debt. No
  `Co-Authored-By` trailer or any other Claude attribution.
- `git -C <worktree> add -u` **only**; add a required new file explicitly by path. Never
  `git add -A` / `git add .`.
- Commit with a quoted heredoc: `git -C <worktree> commit -F - <<"EOF" … EOF`.
- Do **not** merge, rebase, or switch branches.

## Boundaries
- Stay inside your **assigned** worktree; never `cd` to the base repo or touch the base branch.
- **Never create a worktree** — no `git worktree add`, no `EnterWorktree`; yours is given.
- **Never merge, never open a PR, never close or edit the issue.** Comments are fine.
- Unsatisfied blocker, a done-check that can't pass, or a human decision needed — **stop and
  report**.
