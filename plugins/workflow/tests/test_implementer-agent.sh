#!/usr/bin/env bash
#
# Tests for agents/implementer.md — the builder for a session orchestrating its own subagents.
#
# The agent is prose — not executable code — so we validate the two input shapes
# and, above all, that the obligations the run depends on are all still stated
# (this test is the structural regression lock for the issue contract):
#
#   1. File exists at the expected discovery path; model pins to sonnet (the
#      fallback for a spawn that omits an override) and effort is high.
#   2. Both input shapes are described: issue (number + body + worktree +
#      issue-<N> branch) and work order (plan text + worktree + branch).
#   3. Orchestrate obligations intact: search-before-writing, TDD-first,
#      central-mechanism rule, mock-debt declaration, C5 commit rules
#      (one-sentence message, add -u only, no co-author trailer, heredoc),
#      worktree boundaries (never create worktrees, never push/merge).
#
# Run: bash plugins/workflow/tests/test_implementer-agent.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
AGENT_FILE="$PLUGIN_ROOT/agents/implementer.md"
# The contract body lives in infra's implementer box (one source for the subagent and the
# session-lane workers); the agent keeps frontmatter, Input and Output and points at it.
BOX_FILE="$PLUGIN_ROOT/../infra/boxes/implementer/CLAUDE.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
echo "test: agent file exists at the expected discovery path"
if [ -f "$AGENT_FILE" ]; then
    ok "implementer.md present at agents/implementer.md"
else
    no "implementer.md missing at $AGENT_FILE"
fi

content=""
agent=""
if [ -f "$AGENT_FILE" ]; then
    agent="$(cat "$AGENT_FILE")"
fi
if [ -f "$BOX_FILE" ]; then ok "box contract present"; else no "box contract missing at $BOX_FILE"; fi
content="$agent
$(cat "$BOX_FILE" 2>/dev/null)"

echo "test: the agent points at the box contract by its stable kit path"
assert_contains "reads the box file first" "$agent" "~/.claude/kit/infra/boxes/implementer/CLAUDE.md"

# ---------------------------------------------------------------------------
echo "test: frontmatter — name, model: sonnet pin, and high effort"
assert_contains "name field present" "$content" "name: implementer"
assert_contains "model pinned to sonnet" "$content" "model: sonnet"
assert_contains "the spawner is told when to use opus" "$content" "Pass \`model: opus\` only for complex work"
assert_contains "effort is high" "$content" "effort: high"
assert_not_contains "never max" "$content" "effort: max"

# ---------------------------------------------------------------------------
echo "test: issue input shape present (orchestrate contract)"
assert_contains "issue number + body input" "$content" "issue number"
assert_contains "acceptance criteria in body" "$content" "## Acceptance criteria"
assert_contains "issue branch naming" "$content" "issue-<N>"
assert_contains "absolute worktree path input" "$content" "absolute worktree path"

# ---------------------------------------------------------------------------
echo "test: described for a session orchestrating its own subagents, not as a lane's part"
assert_contains "says who it is for" "$agent" "orchestrating its own subagents"
assert_not_contains "no /adhoc claim" "$agent" "Used by /adhoc"

echo "test: work order input shape present"
assert_contains "work order shape named" "$content" "Work order"
assert_contains "plan text input" "$content" "plan text"

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — search-before-writing step"
assert_contains "searches for reusable code first" "$content" "code to reuse or extend"
assert_not_contains "no deleted dedup-search skill" "$content" "dedup-search"

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — TDD-first"
assert_contains "TDD-first step" "$content" "TDD-first"
assert_contains "failing test first" "$content" "failing"

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — central-mechanism rule"
assert_contains "central mechanism built real" "$content" "## Central mechanism"
assert_contains "boundary mocks allowed" "$content" "mocks (clock, third-party API"

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — mock-debt declaration"
assert_contains "mock-debt line format" "$content" "## Mock-debt"
assert_contains "mocked-what declaration" "$content" "Mocked: <what>"
assert_contains "deferred-to-integration escape" "$content" "deferred to integration"

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — C5 commit rules"
assert_contains "one-sentence commits" "$content" "One-sentence commit message"
assert_contains "add -u only" "$content" "add -u"
assert_not_contains "no git add -A instruction leak" "$content" "use git add -A"
assert_contains "no co-author trailer" "$content" "No
  \`Co-Authored-By\` trailer"
assert_contains "heredoc commit" "$content" 'commit -F -'

# ---------------------------------------------------------------------------
echo "test: orchestrate obligations intact — worktree boundaries"
assert_contains "never create worktrees" "$content" "Never create a worktree"
assert_contains "including EnterWorktree" "$content" "no \`EnterWorktree\`"
assert_contains "no merge/rebase/branch switching" "$content" "not** merge, rebase"
assert_contains "never merge, PR, close or edit" "$content" "Never merge, never open a PR, never close or edit"
# push is DELIBERATELY allowed now — the worker pushes its own branch. Only the
# irreversible, outward-facing writes are the main thread's.
assert_not_contains "push is not forbidden" "$content" "Do **not** push"
assert_contains "stop and report on blockers" "$content" "stop and report"

echo "test: the subagent reads the issue thread first (the box no longer says so; run-issue injects it)"
assert_contains "the agent reads the comments first" "$agent" "gh issue view <N> --comments"
assert_contains "says why: rulings live in comments" "$agent" "not** in the body"

echo "test: the box carries no plan/deviation/consult machinery — the module's prompt does"
assert_not_contains "no consult" "$content" "Consult"
assert_not_contains "no deviation" "$content" "Deviation"
assert_not_contains "no Report heading in the box" "$(cat "$BOX_FILE" 2>/dev/null)" "## Report"
assert_contains "the prompt carries the issue, context and report shape" "$content" "Your prompt carries the issue"
assert_not_contains "no advisor: Claude Code turns it off" "$content" "advisor"

echo "test: the context map is gone"
assert_not_contains "no CONTEXT-MAP.md" "$content" "CONTEXT-MAP"

echo "test: commit-per-green-sub-step is framed as RECOVERY, not hygiene"
assert_contains "commits after every green sub-step" "$content" "Commit after every green sub-step"
assert_contains "names it the recovery mechanism" "$content" "recovery mechanism"
assert_contains "explains the resume-from-last-commit property" "$content" "resumes from your **last commit**"

echo "test: a subagent reports in its final text"
assert_not_contains "no SendMessage" "$content" "SendMessage"
assert_contains "a subagent reports in its final text" "$agent" "running as a subagent"
assert_contains "the agent reports as in its own Output" "$agent" "Report as in Output below"

# ---------------------------------------------------------------------------
echo "test: done-check obligation intact"
assert_contains "run the project's done-check" "$content" "done-check"
assert_contains "honest failure reporting" "$content" "report the failure honestly"

# ---------------------------------------------------------------------------
# /orchestrate's scheduler reads this agent's result through BUILT_SCHEMA
# { n, branch, worktree, head, failed } and DRAINS THE RUN on `failed` — in two
# places (the build guard and the fix loop). `head` is the fix loop's delta base,
# and a Workflow cannot shell out to rev-parse it, so the sha must ride back here.
# None of that is in the Output contract below unless it is NAMED: the signal
# survives only by the structured-output layer inferring `failed` from
# "done-check: fail" prose. Name the fields so the contract and the schema agree.
echo "test: the Output contract names the fields the orchestrate schema reads"
assert_contains "issue number returned" "$content" "\`n\`"
assert_contains "worktree returned" "$content" "\`worktree\`"
assert_contains "branch returned" "$content" "\`branch\`"
assert_contains "post-build HEAD sha returned (the fix loop's delta base)" "$content" "\`head\`"
assert_contains "failed flag returned (it drains the run)" "$content" "\`failed\`"
assert_contains "a red done-check means failed: true" "$content" "failed"

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
