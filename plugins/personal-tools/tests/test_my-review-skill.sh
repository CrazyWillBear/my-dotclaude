#!/usr/bin/env bash
#
# Tests for skills/my-review/SKILL.md — the /my-review slash-command prose.
#
# The skill is prose — not executable code. It is a main-thread launcher that spawns the
# my-review agent, whose frontmatter alone pins the model and effort: one reviewer setting
# for every change, so the skill has no tier to judge and nothing to ask. We validate:
#
#   1. File exists at the expected discovery path.
#   2. Frontmatter names the skill and drops the `agent:` executor (it now
#      spawns the agent explicitly via the Agent tool instead of running inside
#      it) and declaring Agent in allowed-tools — and NOT AskUserQuestion.
#   3. No routing: no tier, no fable, no model or effort override on the spawn.
#   4. The spawn uses subagent_type: personal-tools:my-review.
#   5. $ARGUMENTS passes through to the agent as the target.
#
# Run: bash plugins/personal-tools/tests/test_my-review-skill.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SKILL_FILE="$PLUGIN_ROOT/skills/my-review/SKILL.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
echo "test: skill file exists at the expected discovery path"
if [ -f "$SKILL_FILE" ]; then
    ok "SKILL.md present at skills/my-review/SKILL.md"
else
    no "SKILL.md missing at $SKILL_FILE"
fi

content=""
if [ -f "$SKILL_FILE" ]; then
    content="$(cat "$SKILL_FILE")"
fi

# ---------------------------------------------------------------------------
echo "test: frontmatter names the skill, drops the agent: executor"
assert_contains "name field present" "$content" "name: my-review"
assert_not_contains "agent: executor dropped" "$content" "agent: my-review"

# ---------------------------------------------------------------------------
echo "test: allowed-tools declares Agent, and never AskUserQuestion"
assert_contains "allowed-tools present" "$content" "allowed-tools:"
assert_contains "Agent tool allowed" "$content" "Agent"
assert_not_contains "nothing is asked" "$content" "AskUserQuestion"

# ---------------------------------------------------------------------------
echo "test: one reviewer setting for every change — the agent's frontmatter, never a pick"
assert_contains "says what runs" "$content" "opus at medium effort"
assert_not_contains "no fable" "$content" "fable"
assert_not_contains "no higher effort for complex" "$content" "xhigh"
assert_not_contains "no tier to judge" "$content" "--complexity"
assert_not_contains "no model override" "$content" 'model: "'
assert_not_contains "no effort override" "$content" 'effort: "'
assert_contains "subagent_type named" "$content" "subagent_type: personal-tools:my-review"

# ---------------------------------------------------------------------------
echo "test: \$ARGUMENTS passes through as the target"
assert_contains 'ARGUMENTS pass-through' "$content" '$ARGUMENTS'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
