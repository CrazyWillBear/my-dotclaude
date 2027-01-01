---
name: my-review
description: Deep, security-weighted review of your changes or a PR — spawns the my-review agent on the local diff or the named PR. Read-only, report-only. Use for "/my-review", "/my-review <PR#>".
argument-hint: "[PR number/URL]; empty = review the local working diff"
allowed-tools: Agent
---

You are the main-thread launcher for the `my-review` agent. Every change gets the same reviewer,
opus at medium effort, so there is nothing to pick and nothing to ask. The agent's frontmatter pins
both: pass no override.

Spawn it with one `Agent` call, `subagent_type: personal-tools:my-review`. Hand it the target — a PR
number/URL if `$ARGUMENTS` names one, else the local working diff (`git diff HEAD`). Relay its report
**verbatim**.

`/orchestrate` does **not** invoke this skill — there the issue's complexity tier decides the
reviewer model, and the module runs the review itself.
