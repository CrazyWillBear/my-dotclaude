#!/usr/bin/env bash
#
# Tests for skills/adhoc/SKILL.md — the ad-hoc lane: one explicit unit of work as a one-issue run,
# driven in the background. Grep tests; each pins an instruction whose loss fails silently.
#
# Run: bash plugins/workflow/tests/test_adhoc-skill.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_FILE="$SCRIPT_DIR/../skills/adhoc/SKILL.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

[ -f "$SKILL_FILE" ] || { printf '  FAIL: SKILL.md missing at %s\n' "$SKILL_FILE"; exit 1; }
BODY="$(cat "$SKILL_FILE")"
FM="$(sed -n '/^---$/,/^---$/p' "$SKILL_FILE")"

echo "test: frontmatter"
assert_contains "name" "$FM" "name: adhoc"
assert_contains "may spawn the merger" "$FM" "Agent"

echo "test: explicit or nothing"
for w in "**What**" "**Where**" "**Done**"; do assert_contains "names $w" "$BODY" "$w"; done
assert_contains "ambiguity builds nothing" "$BODY" "build nothing"

echo "test: the issue is the worker's whole brief"
assert_contains "an existing issue can be named" "$BODY" "gh issue view <N>"
assert_contains "otherwise one is filed" "$BODY" "gh issue create"
assert_contains "with its tier label" "$BODY" "--label tier:<t>"
assert_contains "decisions made in chat reach the worker" "$BODY" "gh issue comment"
assert_contains "hitl and prd are never built" "$BODY" "\`hitl\` or \`prd\`"
assert_contains "never prompts on the tier" "$BODY" "Never prompt to confirm it"
assert_contains "the launch branch must be on origin" "$BODY" "git ls-remote --exit-code --heads origin"

echo "test: a run, driven in the background"
assert_contains "launched for one issue" "$BODY" "launch.sh\" <runid> --issues <N>"
assert_contains "driven by the script" "$BODY" "drive.sh\" <runid>"
assert_contains "in the background" "$BODY" "run_in_background: true"
assert_contains "no polling" "$BODY" "never wait or poll"
assert_contains "the session never enters the run's worktree" "$BODY" "Do not \`EnterWorktree\`"
assert_contains "several at once" "$BODY" "Several can run at once"

echo "test: what wakes the session"
assert_contains "one table, shared with /orchestrate" "$BODY" "skills/orchestrate/SKILL.md"
assert_contains "the complex-tier question goes to the owner" "$BODY" "never answer it yourself"
assert_contains "the driver is restarted after acting" "$BODY" "start \`drive.sh\` again"
assert_contains "giving up cleans up" "$BODY" "end-run.sh\" <runid> --adhoc"
assert_contains "a live driver is stopped before acting on its run" "$BODY" "stop that background task first"

echo "test: long calls, failures and dead ends"
assert_contains "script calls get the long timeout" "$BODY" "timeout: 600000"
assert_contains "giving up runs in the background" "$BODY" "\`end-run.sh\` with \`run_in_background: true\`"
assert_contains "a blocked issue is not launched" "$BODY" "open \`## Blocked by\`"
assert_contains "a failed push or PR is rerun" "$BODY" "pr: none"
assert_contains "a dead end is cleaned up" "$BODY" "nothing-to-do:"
assert_contains "an unreadable pause is held" "$BODY" "paused: #N"
assert_contains "a repeating error detaches" "$BODY" "--detach"

echo "test: nothing is published unasked, and the closing note is relayed"
assert_contains "unpushed commits are checked" "$BODY" "git log --oneline origin/<branch>..HEAD"
assert_contains "the will-not-close note is relayed" "$BODY" "NOTE:"

echo "test: the old subagent chain is gone"
for w in "workflow:implementer" "workflow:planner" "personal-tools:my-review" "merge-fold.sh" "Offered, never taken"; do
    assert_not_contains "no $w" "$BODY" "$w"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
