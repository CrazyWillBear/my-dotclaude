#!/usr/bin/env bash
#
# Tests for README.md — infra's own prose. Grep tests: they prove a string describing each
# surviving piece is present, and that the removed machinery is not described any more.
# Each script's behavior is pinned by its own test_*.sh.
#
# Run: bash plugins/infra/tests/test_readme.sh   (non-zero if any fail)

# shellcheck disable=SC2088  # the literal ~ paths are the prose being grepped for
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
README_FILE="$PLUGIN_ROOT/README.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }

if [ ! -f "$README_FILE" ]; then
    printf '  FAIL: README.md missing at %s\n' "$README_FILE"
    exit 1
fi
BODY="$(cat "$README_FILE")"

echo "test: every surviving script is described"
for s in link-kit.sh review-cmd.sh review-counts.sh reap.sh env-pairs.sh worker-env.sh common-git-dir.sh; do
    assert_contains "$s" "$BODY" "$s"
done

echo "test: the one fixed path"
assert_contains "the kit link" "$BODY" "~/.claude/kit/infra"
assert_contains "personal-tools is linked too" "$BODY" "~/.claude/kit/personal-tools"
assert_contains "never a relative path" "$BODY" "never by relative path"

echo "test: boxes"
assert_contains "boxes live under the kit" "$BODY" "~/.claude/kit/boxes/<role>"
for r in implementer planner reviewer; do assert_contains "the $r box" "$BODY" "$r/CLAUDE.md"; done
assert_contains "no user MCP servers, plugins or memory" "$BODY" "none of the user's MCP servers"

echo "test: the reviewer"
assert_contains "the issue form" "$BODY" "review-cmd.sh issue <model> <effort>"
assert_contains "the integration form" "$BODY" "review-cmd.sh integration <model> <effort>"
assert_contains "the counts contract" "$BODY" "<H> high, <M> medium, <L> low"
assert_contains "unreadable is never clean" "$BODY" "an unreadable review is never a clean one"

echo "test: the tripwire and the reaper"
assert_contains "common-git-dir is the containment tripwire" "$BODY" "containment tripwire"
assert_contains "reap finds processes by tag" "$BODY" "ORCH_WORKER"

echo "test: the removed machinery is not described"
for gone in spawn.sh worker-cmd worker-report worker-resume escalate.sh consult.sh claude-report \
            codex session-status session-gc resolve-tier review-guard swarm; do
    assert_not_contains "no $gone" "$BODY" "$gone"
done
assert_contains "an old model-tiers.json override is said to be ignored" "$BODY" \
    "\`~/.claude/model-tiers.json\` override is no longer read"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
