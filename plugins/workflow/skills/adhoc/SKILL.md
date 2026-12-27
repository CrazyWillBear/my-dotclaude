---
name: adhoc
description: Build one explicit unit of work with you present, as a subagent chain on the main thread — classify, worktree, plan (standard only), implement, my-review, fresh-implementer fix rounds, fold, and an offered merge. No sessions, no run log, no PR. Use for "/adhoc", or when /orchestrate routes a single explicit task here.
argument-hint: "<what to build, where, and how you'd know it's done>"
allowed-tools: Read, Grep, Bash, Agent, Skill, AskUserQuestion
---

One unit of work, built while you watch: **What**, **Where** and **Done** are all in the message
(if one is missing, discuss — build nothing). It is a chain of subagents you spawn, and when it
ends you still hold the context.

**The roster** is `/orchestrate`'s (`run-issue.sh`), model and effort. Every step spawns through the
`Agent` tool: always pass both `model` and `effort`. It takes no advisor, so haiku builds without one
here; the plan and the reviews carry it:

| tier | planner | implementer | reviewer |
|---|---|---|---|
| trivial | — | haiku `xhigh` | sonnet `high` |
| standard | sonnet `high` | haiku `xhigh` | sonnet `high` |
| complex | — | opus `medium` | opus `high` |

1. **Classify** from the message alone, by the `/classify-task` rubric — no Explore fan-out:
   trivial, standard or complex. Never prompt to confirm it; say what you picked.
2. **Worktree** — `EnterWorktree(name: "adhoc-<slug>")` unless you are already in a linked worktree.
3. **Plan (standard only)** — spawn `workflow:planner` as the roster says. Trivial and complex
   self-plan.
4. **Build** — spawn `workflow:implementer` as the roster says, handing it the work order:
   the plan (or the task), the absolute worktree path, and the branch.
5. **Review** — spawn `personal-tools:my-review` as the roster says, on the branch's commits.
   Hand it the full task (issue text, decisions made here, the plan if there is one) and tell it a
   requirement or decision the code breaks or misses is a finding. Always a subagent you spawn: it never inherits this conversation, so the review is fresh.
6. **Fix rounds** — a **fresh** `workflow:implementer` per round, handed the review's high and
   medium findings, then review again. Never the implementer that wrote the code. After two
   reviews that still carry high or medium findings, the next rounds use the tier above
   (trivial → standard → complex), its reviewer included. On complex, stop when a
   round does not reduce high + medium below the round before, or after 6 rounds in all; lows are listed,
   never fixed.
7. **Preview and offer** — from the worktree,
   `bash "${CLAUDE_PLUGIN_ROOT}/scripts/merge-fold.sh" --preview <target>` prints `clean` or
   `conflict <paths>` against `dev`/`main` without touching anything; then **offer** the merge
   with that result in view. Offered, never taken.

Report the branch, the commits, the last review's counts, and anything left open.
