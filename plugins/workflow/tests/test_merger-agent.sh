#!/usr/bin/env bash
#
# Tests for agents/merger.md — the /orchestrate merger agent prose.
#
# The agent is prose — not executable code — so we validate its frontmatter pins
# and the output contract orchestrate's MERGE_SCHEMA reads:
#
#   1. File exists at the expected discovery path.
#   2. Frontmatter pins name: merger, model: sonnet, and effort: medium.
#      orchestrate's merger spawn passes no explicit model or effort, so this
#      pin governs outright. The merger is never tier-routed: it is the single
#      serial resolver of the fold's conflicted REMAINDER (not the whole queue —
#      merge-fold.sh lands the conflict-free branches with no model), and a bad conflict
#      resolution corrupts the base branch for every issue in the run — so it
#      never gets a cheap model.
#   3. The per-issue output line carries the MERGE COMMIT SHA. MERGE_SCHEMA
#      requires it and the main thread quotes it in the close comment ("Merged in
#      <mergeCommit>"); an output contract that never asks for it leaves schema
#      coercion to invent one.
#
# Run: bash plugins/workflow/tests/test_merger-agent.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
AGENT_FILE="$PLUGIN_ROOT/agents/merger.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
echo "test: agent file exists at the expected discovery path"
if [ -f "$AGENT_FILE" ]; then
    ok "merger.md present at agents/merger.md"
else
    no "merger.md missing at $AGENT_FILE"
fi

content=""
if [ -f "$AGENT_FILE" ]; then
    content="$(cat "$AGENT_FILE")"
fi

# ---------------------------------------------------------------------------
echo "test: frontmatter pins name: merger, model: sonnet, effort: medium"
assert_contains "name field present" "$content" "name: merger"
assert_contains "model pinned to sonnet" "$content" "model: sonnet"
assert_not_contains "no opus merger" "$content" "model: opus"
assert_not_contains "model: inherit is gone" "$content" "model: inherit"
assert_contains "effort pinned to medium" "$content" "effort: medium"

# ---------------------------------------------------------------------------
echo "test: the output contract asks for the merge commit sha (MERGE_SCHEMA needs it)"
assert_contains "merge commit sha requested per issue" "$content" "merge commit sha"
assert_contains "the sha is read off the base branch" "$content" "rev-parse HEAD"

# ---------------------------------------------------------------------------
# The fold is what keeps the merger OFF the clean path: merge-fold.sh lands
# every conflict-free branch with plain git, and the agent only resolves the
# remainder. If this wiring rots, the expensive model silently goes back to doing
# merges that never needed it — and nothing else would catch that.
echo "test: a dead predecessor merger's leftovers are cleared, and its committed merge gated, never redone"
assert_contains "a step before everything else" "$content" "### Step 0 — before anything"
assert_contains "the merger claims the merge under the run lock first" "$content" 'scripts/handle-report.sh" <runid> --merging <N>'
assert_contains "anything but a claim stops it untouched, returning the line verbatim" "$content" "Anything else (after the busy retries) → stop at once, touch nothing, and return that line verbatim"
assert_contains "an unclean worktree is a returned stop line" "$content" "return \`cannot clean <base>: <the status lines>\`"
assert_contains "a merge in progress is aborted" "$content" "a dead predecessor merger's leftovers"
assert_contains "<base> is the orchestration worktree, not the base repo" "$content" "the **orchestration worktree** (\`<base>\` below"
assert_not_contains "the base-repo wording is gone" "$content" "base-repo path"
assert_contains "the branch is checked before any cleanup" "$content" "Before any cleanup, \`git -C <base> rev-parse --abbrev-ref HEAD\` must print the run branch the conflict line names (\`orchestrate-<runid>\`)"
assert_contains "a wrong branch is a returned stop line" "$content" "return \`cannot clean <base>: on <branch>, not orchestrate-<runid>\`"
assert_contains "a merge in progress is aborted only when there is one" "$content" "\`git -C <base> merge --abort\` only if \`MERGE_HEAD\` exists"
assert_contains "a revert in progress too" "$content" "\`git -C <base> revert --abort\` if \`REVERT_HEAD\` exists"
assert_contains "index and worktree restored from HEAD (staged leftovers too)" "$content" "git -C <base> restore --source=HEAD --staged --worktree -- ."
assert_contains "untracked leftovers removed, ignored ones kept" "$content" "git -C <base> clean -fd\` (no \`-x\`"
assert_contains "and the result checked" "$content" "\`git -C <base> status --porcelain\` must be empty"
assert_not_contains "the index-only checkout is gone" "$content" "checkout -- ."
assert_contains "Boundaries allow exactly that" "$content" "beyond Step 0's cleanup"
assert_contains "an issue already in HEAD is not re-merged" "$content" "already an ancestor of HEAD"
assert_contains "only a conflict pause whose merge was committed and not reverted" "$content" "Only for a \`conflict\` pause"
assert_contains "a reverted predecessor merge is a conflict-stop" "$content" "\`This reverts commit <merge sha>\`) → report a conflict-stop"
assert_contains "a post-fold pause always takes the post-fold path" "$content" "A \`post-fold\` pause always takes Step 2's post-fold path"
assert_contains "every fix commit is gated again" "$content" "After any fix commit, run the gate again"
assert_contains "but gated on the done-check" "$content" "run the done-check gate on HEAD"

echo "test: the merger runs merge-fold.sh first and only resolves the remainder"
assert_contains "invokes the fold helper" "$content" "scripts/merge-fold.sh"
assert_contains "remainder fold allows upstream drift after the launch check" "$content" 'scripts/merge-fold.sh" --allow-behind <base-branch>'
assert_contains "the fold runs before any hand merge" "$content" "run the fold first"
assert_contains "merged lines are not re-merged" "$content" "Do not re-merge it"
assert_contains "the agent's job is the remainder" "$content" "resolve the remainder"
assert_contains "every hand merge is a merge commit (fold_sha finds folds by their merge commit)" "$content" "\`git -C <base> merge --no-ff issue-<N>\`"
assert_not_contains "no fast-forwardable hand merge" "$content" "\`git -C <base> merge issue-<N>\`"
assert_contains "explains the fold is order-dependent by design" "$content" "order-dependent by design"

# ---------------------------------------------------------------------------
# The merger continues through the batch after a stop ("After all merges" runs
# regardless), so ONE batch can stop on SEVERAL issues. MERGE_SCHEMA therefore reads
# `conflictStops` as a LIST — and each entry must carry the WORKTREE PATH, or the report
# cannot tell the user where to go look.
#
# The previous assertion here just grepped the word "conflict-stop", which this file
# already contained before the feature existed: it passed with the feature deleted. These
# are anchored on the behaviour they name.
echo "test: the merger reports ALL conflict-stops in a batch, each with its worktree"
assert_contains "every stop is reported, not just the first" "$content" "report **all** of them"
assert_contains "a stop carries the worktree path to look in" "$content" "its worktree path"
assert_contains "a stop carries its reason" "$content" "the reason (unresolvable, or red"
assert_contains "an unverified resolution is never kept" "$content" "Never keep an unverified resolution"

# ---------------------------------------------------------------------------
# The workers ran their tests against provisioned resources (a test DB, a service URL) whose
# env pairs live in the run dir. A done-check without them skips those tests, and a bad
# conflict resolution lands green — so the merger runs the done-check through with-env.sh.
echo "test: the merger runs the done-check with the issues' provisioned env"
assert_contains "gets the run id" "$content" "run id"
assert_contains "done-check goes through with-env.sh" "$content" 'scripts/with-env.sh" <runid> <N>,<N>,... -- <done-check'
assert_contains "a compound done-check is wrapped in bash -c" "$content" "-- bash -c '<done-check>'"
assert_contains "values are never read or echoed" "$content" "never print"

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
