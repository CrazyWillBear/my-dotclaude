#!/usr/bin/env bash
#
# Tests for skills/to-issues/SKILL.md — the slicing skill's prose.
#
# The skill is prose — not executable code — so we validate its structure and the
# content obligations its consumers depend on:
#
#   1. File exists at the expected discovery path, with the required frontmatter.
#   2. The slice body template is intact (What to build / Central mechanism /
#      Acceptance criteria / Blocked by) and slices publish in dependency order.
#   3. The agent-loop labels exist and every slice carries `ready-for-agent`.
#   4. (tier labels) Every slice is ALSO born with a complexity tier —
#      `tier:trivial|standard|complex` — assigned here, at slice time, by
#      classify-task's rubric (referenced, never copied — one source), and persisted
#      as a LABEL on `gh issue create`.
#   5. The slicing side of routing: writing the issue to lower its tier, split or
#      keep whole (incl. the migration shapes), and no unroutable slice filed
#      ready-for-agent.
#
#      Why here: /orchestrate routes each issue's planner/implementer/reviewer
#      models by its tier. That tier used to be guessed at launch by a cheap haiku
#      leaf — ungrounded and thrown away after the run. This skill already explored
#      the repo (or read the PRD) to cut the slices, so it is the cheapest place in
#      the whole flow that can tier them for real. /orchestrate then just READS the
#      label (and backfills any issue that lacks one).
#
# Run: bash plugins/workflow/tests/test_to-issues-skill.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SKILL_FILE="$PLUGIN_ROOT/skills/to-issues/SKILL.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
echo "test: skill file exists at the expected discovery path"
if [ -f "$SKILL_FILE" ]; then
    ok "SKILL.md present at skills/to-issues/SKILL.md"
else
    no "SKILL.md missing at $SKILL_FILE"
fi

content=""
if [ -f "$SKILL_FILE" ]; then
    content="$(cat "$SKILL_FILE")"
fi

# ---------------------------------------------------------------------------
echo "test: frontmatter carries the name + description"
assert_contains "name field present"        "$content" "name: to-issues"
assert_contains "description field present" "$content" "description:"

# ---------------------------------------------------------------------------
echo "test: the slice body template is intact"
assert_contains "What to build heading"        "$content" "## What to build"
assert_contains "Central mechanism heading"    "$content" "## Central mechanism"
assert_contains "Acceptance criteria heading"  "$content" "## Acceptance criteria"
assert_contains "Blocked by heading"           "$content" "## Blocked by"
assert_contains "slices publish in dependency order" "$content" "Publish in dependency order"

# ---------------------------------------------------------------------------
echo "test: the agent-loop labels are ensured and applied"
assert_contains "ready-for-agent label created" "$content" "gh label create ready-for-agent"
assert_contains "hitl label created"            "$content" "gh label create hitl"
assert_contains "e2e-gate label created"        "$content" "gh label create e2e-gate"
assert_contains "mock-debt label created"       "$content" "gh label create mock-debt"
assert_contains "every slice is ready-for-agent" "$content" "--label ready-for-agent"

# --- tier at slice time ----------------------------------------------------
echo "test: each slice is assigned a complexity tier at slice time"
assert_contains "tier step named"            "$content" "Give each slice a complexity tier"
assert_contains "classify-task rubric cited" "$content" "classify-task"
assert_contains "the rubric is referenced, not copied" "$content" "rubric](../classify-task/SKILL.md) (its Step 3"
assert_contains "when unsure → standard" "$content" "When unsure → standard"
assert_not_contains "the old rubric copy is gone" "$content" "Size is not the signal"
assert_not_contains "under-tiering is no longer the expensive mistake" "$content" "under-tiering is the expensive"
assert_contains "the tier is grounded in the exploration already done" \
    "$content" "exploration you have **already** done"

echo "test: how the issue is written can lower its tier"
assert_contains "writing lowers the tier" "$content" "can lower its tier"
assert_contains "pin the decision" "$content" "pin the decision"
assert_contains "check in acceptance criteria" "$content" "check into the acceptance criteria"
assert_contains "make a miss loud" "$content" "make a miss loud"
assert_contains "list the call sites" "$content" "list the call sites"

echo "test: split or keep whole, and the migration shapes"
assert_contains "split-or-keep-whole rule" "$content" "Split or keep whole"
assert_contains "≤ ~3 coupled slices → one complex issue" "$content" "≤ ~3 tightly coupled slices"
assert_contains "complex core + cheap edges" "$content" "complex core"
assert_contains "pioneer then fan-out" "$content" "Pioneer then fan-out"
assert_contains "fan-out blocked by the pioneer" "$content" "\`Blocked by\` the pioneer"
assert_contains "no-pioneer shape" "$content" "no pioneer"

echo "test: unroutable slices are not filed ready-for-agent"
assert_contains "routability gate applied" "$content" "Routable?"
assert_contains "unroutable not filed ready" "$content" "never file it \`ready-for-agent\`"

echo "test: the three tier labels are ensured before the slices are filed"
assert_contains "tier:trivial label created"  "$content" "gh label create tier:trivial"
assert_contains "tier:standard label created" "$content" "gh label create tier:standard"
assert_contains "tier:complex label created"  "$content" "gh label create tier:complex"

echo "test: every slice is created carrying its tier label"
assert_contains "gh issue create carries --label tier:" "$content" "--label tier:"

echo "test: the tier is shown in the approval quiz and the final report"
assert_contains "tier shown in the step-4 quiz table" "$content" "quiz table"
assert_contains "tier column in the report table"     "$content" "→ tier →"

echo "test: the tier is a routing hint for /orchestrate, not a slicing decision"
assert_contains "orchestrate named as the consumer" "$content" "/orchestrate"

# ---------------------------------------------------------------------------
echo "test: PRD mode never modifies the PRD"
assert_contains "PRD is read-only" "$content" "never modify it"
assert_not_contains "no gh issue edit against the PRD" "$content" "gh issue edit"

# ---------------------------------------------------------------------------
echo "test: a PRD with no Testing Decisions still gets a central mechanism and gate"
assert_contains "derives the mechanism from the Success checklist" "$content" "Success checklist"
assert_contains "confirms the derived mechanism in the quiz"       "$content" "no Testing Decisions"

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
