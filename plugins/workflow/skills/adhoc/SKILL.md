---
name: adhoc
description: Build one explicit unit of work with you present, as a subagent chain on the main thread — classify, worktree, plan (complex only), implement, my-review, fresh-implementer fix rounds, fold, and an offered merge. No sessions, no run log, no PR. Use for "/adhoc", or when /orchestrate routes a single explicit task here.
argument-hint: "<what to build, where, and how you'd know it's done>"
allowed-tools: Read, Grep, Bash, Agent, Skill, AskUserQuestion
---

One unit of work, built while you watch: **What**, **Where** and **Done** are all in the message
(if one is missing, discuss — build nothing). It is a chain of subagents you spawn, and when it
ends you still hold the context.

**The roster.** Every step spawns through the `Agent` tool, which takes a model name and no advisor
— so standard builds on sonnet rather than `/orchestrate`'s haiku-with-advisor:

| tier | planner | implementer | reviewer |
|---|---|---|---|
| trivial | — | haiku | sonnet |
| standard | — | sonnet | sonnet |
| complex | opus | opus | opus |

1. **Classify** from the message alone, by the `/classify-task` rubric — no Explore fan-out:
   trivial, standard or complex. Never prompt to confirm it; say what you picked.
2. **Worktree** — `EnterWorktree(name: "adhoc-<slug>")` unless you are already in a linked worktree.
3. **Plan (complex only)** — spawn `workflow:planner` at the roster's planner model. Trivial and standard
   self-plan.
4. **Build** — spawn `workflow:implementer` at the roster's implementer model, handing it the work order:
   the plan (or the task), the absolute worktree path, and the branch.
5. **Review** — spawn `personal-tools:my-review` at the roster's reviewer model on the branch's commits.
   Always a subagent you spawn: it never inherits this conversation, so the review is fresh.
6. **Fix rounds** — a **fresh** `workflow:implementer` per round, handed the review's high and
   medium findings, then review again. Never the implementer that wrote the code. Stop when a
   round does not reduce high + medium below the round before, or after 6 rounds; lows are listed,
   never fixed.
7. **Preview and offer** — from the worktree,
   `bash "${CLAUDE_PLUGIN_ROOT}/scripts/merge-fold.sh" --preview <target>` prints `clean` or
   `conflict <paths>` against `dev`/`main` without touching anything; then **offer** the merge
   with that result in view. Offered, never taken.

Report the branch, the commits, the last review's counts, and anything left open.
