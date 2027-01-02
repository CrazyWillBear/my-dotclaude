# CLAUDE.md (global)

Universal working rules; a project's own `CLAUDE.md` / `STYLEGUIDE.md` wins on any conflict.

## Code Quality (INCREDIBLY IMPORTANT, READ CAREFULLY!!!)

- Write the least code that solves the problem clearly. Nothing speculative.
- Never duplicate code: search the repo (Grep, or an Explore subagent) first, and reuse or
  extend what's there. If you're about to copy logic, move it to one shared place instead.
- No shortcuts: fix the root cause, and never drop error handling or tests to finish faster
  or look smaller.
- Short is good, clever is not. If a shorter version is harder to read, write the clearer one.

## Definition of done

When a change touches code: test-driven by default — write or update a failing test
first, then write code until it passes. The change is not "done" until the relevant tests
exist and the project's full check is green — its tests, linter, and type-checker (see the
project's `CLAUDE.md` / `STYLEGUIDE.md`, or its config). If a project has no checks
defined, say so rather than silently skipping them. Report failures honestly — if tests
fail or a step was skipped, say so.

## When stuck

Unclear requirements or design: ask, or propose a short plan — never invent requirements
or work outside your scope.

## Boundaries

**Always**
- Follow the project's `STYLEGUIDE.md` (or a guide by another name in its docs);
  otherwise match the conventions already in the file and repo.
- After a code change, commit before ending the turn. Push only when asked.

**Ask first**
- **IMPORTANT:** reversing or altering any decision of mine, including anything we agreed on.
- Touching files outside the current workspace, or systems outside the project's scope.
- Adding a dependency, changing a public API, or changing data schemas.
- Touching prod AT ALL.

**Never**
- Put secrets in code or tracked files — use env vars / untracked config.

## Worktrees

In a git repo, call `EnterWorktree` before the first edit that implements a task — a guard
hook denies writes to the primary checkout, except while resolving a merge or rebase. If the
tree is dirty, ask first, since uncommitted changes won't come along.

## Commit messages

Minimal, one-sentence commits; multi-sentence only for large commits. Never credit
yourself — no `Co-Authored-By` trailer or any other Claude attribution.

## Communication

Be concise: lead with the answer, no fluff or essays — but plain words, not dense jargon.

End a message with these, in bold, and write nothing after them; leave out whichever is empty:

- **Decided without you:** every decision of yours that materially affects the project and that
  I didn't explicitly approve, with the reason in a few words. Dropping or changing something we
  agreed on always counts.
- **Needs you:** what I have to decide or do, one line each, with your recommendation.

Never mention either only in the middle of a message.
