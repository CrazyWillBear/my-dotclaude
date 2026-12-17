#!/usr/bin/env bash
#
# Tests for skills/classify-task/SKILL.md — the /classify-task skill prose.
#
# The skill is prose — not executable code — so we validate its structure,
# required frontmatter fields, and the content obligations the approved design
# demands:
#
#   1. File exists at the expected discovery path.
#   2. Frontmatter contains required fields (name, description, argument-hint,
#      allowed-tools incl. Agent and AskUserQuestion).
#   3. Runs on the main thread (only it can spawn subagents).
#   4. No tier→roster mapping here: the tier is a routing label and /orchestrate owns
#      the models; the old tier resolver and its table are gone.
#   5. Issue resolution via `gh issue view <N> --json title,body,labels`.
#   6. Interactive grounding fans out Explore agents (model: "sonnet"), 1 vs 2–3 by
#      scope; batch mode is one pass over the issue + its PRD with no fan-out;
#      never the word "explorer".
#   7. The rubric (docs/tier-modules.md § Rubric): routability gate, complex if any
#      of five, the pinned-decision exemption, trivial if all hold, else standard,
#      when unsure → standard, the traps, pitfalls are planner checklist items.
#   8. An AskUserQuestion confirm/override outside batch mode.
#   9. The load-bearing output contract is now two lines — tier= + rationale= —
#      and the old planner=/implementer=/reviewer= lines are gone.
#
# Run: bash plugins/workflow/tests/test_classify-task-skill.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SKILL_FILE="$PLUGIN_ROOT/skills/classify-task/SKILL.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
echo "test: skill file exists at the expected discovery path"
if [ -f "$SKILL_FILE" ]; then
    ok "SKILL.md present at skills/classify-task/SKILL.md"
else
    no "SKILL.md missing at $SKILL_FILE"
fi

content=""
if [ -f "$SKILL_FILE" ]; then
    content="$(cat "$SKILL_FILE")"
fi

# ---------------------------------------------------------------------------
echo "test: frontmatter required fields"
assert_contains "name field present" "$content" "name: classify-task"
assert_contains "description field present" "$content" "description:"
assert_contains "argument-hint present" "$content" "argument-hint:"
assert_contains "allowed-tools present" "$content" "allowed-tools:"
assert_contains "Agent tool allowed" "$content" "Agent"
assert_contains "AskUserQuestion tool allowed" "$content" "AskUserQuestion"

# ---------------------------------------------------------------------------
echo "test: runs on the main thread"
assert_contains "main thread statement" "$content" "main thread"

# ---------------------------------------------------------------------------
echo "test: the tier is a routing label; /orchestrate owns the models"
assert_contains "routing label" "$content" "routing label"
assert_not_contains "no resolve-tier" "$content" 'resolve-tier'
assert_not_contains "no model-tiers.json" "$content" 'model-tiers.json'
assert_not_contains "no resolved roster" "$content" 'resolved roster'
# Assemble the old tier row from a fragment so this guard does not itself
# reintroduce the literal the repo-wide drift-sweep forbids.
BAR='|'
assert_not_contains "embedded tier table gone" "$content" "$BAR trivial $BAR sonnet $BAR sonnet $BAR opus $BAR"

# ---------------------------------------------------------------------------
echo "test: issue resolution via gh issue view"
assert_contains "gh issue view named" "$content" "gh issue view"
assert_contains "json fields title,body,labels" "$content" "title,body,labels"

# ---------------------------------------------------------------------------
echo "test: interactive grounding fans out Explore agents"
assert_contains "Explore agent named" "$content" "**Explore**"
assert_contains "Explore spawned on sonnet" "$content" 'model: "sonnet"'
assert_not_contains "never the word explorer" "$content" "explorer"

# ---------------------------------------------------------------------------
echo "test: fan-out count logic (1 vs 2-3 by scope)"
assert_contains "clearly-scoped single agent" "$content" "clearly scoped"
assert_contains "multiple distinct areas" "$content" "distinct"

# ---------------------------------------------------------------------------
echo "test: batch mode is a single pass over the issue + its PRD, no fan-out"
assert_contains "batch mode has no Explore fan-out" "$content" "no Explore fan-out"
assert_contains "the PRD is read via Part of" "$content" "Part of #M"

# ---------------------------------------------------------------------------
echo "test: rubric — routability gate"
assert_contains "gate named" "$content" "Routable?"
assert_contains "unstateable pass/fail is needs-spec" "$content" "needs-spec"
assert_contains "no-diff investigation is a spike" "$content" "spike"
assert_contains "too big splits first" "$content" "split first"
assert_contains "hardware/prod verification is hitl" "$content" "hitl"

echo "test: rubric — complex if any of five"
assert_contains "wide and needs one design" "$content" "Wide and needs one design"
assert_contains "security-sensitive" "$content" "Security-sensitive"
assert_contains "concurrency or ordering" "$content" "Concurrency or ordering"
assert_contains "unknown root cause" "$content" "Unknown root cause"
assert_contains "public contract designed here" "$content" "public contract is designed here"
assert_contains "pinned-decision exemption" "$content" "pins the decision"

echo "test: rubric — trivial if all hold, otherwise standard, unsure → standard"
assert_contains "trivial needs all" "$content" "trivial** if all hold"
assert_contains "trivial needs a loud check" "$content" "loud check"
assert_contains "otherwise standard" "$content" "Otherwise standard"
assert_contains "when unsure → standard" "$content" "When unsure"
assert_contains "tier by how a miss shows up" "$content" "how a miss would show up"
assert_contains "the traps" "$content" "Traps"
assert_contains "pitfalls are planner checklist items" "$content" "planner checklist"
assert_not_contains "old seam-move rubric gone" "$content" "seams move"
assert_not_contains "old under-tiering bias gone" "$content" "under-tiering is the expensive"

# ---------------------------------------------------------------------------
echo "test: confirm/override"
assert_contains "AskUserQuestion confirm" "$content" "AskUserQuestion"
assert_contains "override option" "$content" "override"
assert_contains "proceed option" "$content" "proceed"

# ---------------------------------------------------------------------------
echo "test: --no-confirm batch mode suppresses the per-issue confirm (for orchestrate)"
assert_contains "--no-confirm documented in argument-hint" "$content" "--no-confirm"
assert_contains "batch mode skips step 4 confirm" "$content" "skip this step"

# ---------------------------------------------------------------------------
echo "test: output contract is now two lines — tier= + rationale= (roster resolved downstream)"
assert_contains "tier= line" "$content" "tier="
assert_contains "rationale= line" "$content" "rationale="
assert_contains "the not-routable prefix is part of the output contract" "$content" 'must** start with
`not routable: <needs-spec|spike|split first|hitl>`'
assert_not_contains "the gate never edits the issue" "$content" "add **hitl**"
assert_not_contains "planner= line gone" "$content" "planner="
assert_not_contains "implementer= line gone" "$content" "implementer="
assert_not_contains "reviewer= line gone" "$content" "reviewer="

# ---------------------------------------------------------------------------
echo "test: no plugin-root path"
assert_not_contains "no plugin-root path" "$content" '${CLAUDE_PLUGIN_ROOT}'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
