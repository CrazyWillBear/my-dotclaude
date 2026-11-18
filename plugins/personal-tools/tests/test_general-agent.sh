#!/usr/bin/env bash
#
# Tests for agents/general.md, the generic default subagent.
#
# Subagents inherit the parent's permission mode and, with no `tools:` field, every tool.
# So the contract is mostly what is NOT pinned: no tools list, no permissionMode, and
# model: inherit, so the helper runs with the same model and permissions as its caller.
#
# Run: bash plugins/personal-tools/tests/test_general-agent.sh  (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_FILE="$SCRIPT_DIR/../agents/general.md"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }

echo "test: general agent frontmatter"
if [ ! -f "$AGENT_FILE" ]; then
    no "general.md missing at $AGENT_FILE"
else
    front="$(sed -n '2,/^---$/p' "$AGENT_FILE")"
    if printf '%s\n' "$front" | grep -qx 'name: general'; then ok "name: general"; else no "name: general"; fi
    if printf '%s\n' "$front" | grep -qx 'model: inherit'; then ok "model: inherit"; else no "model: inherit"; fi
    if printf '%s\n' "$front" | grep -q '^description: .'; then ok "has a description"; else no "has a description"; fi
    if printf '%s\n' "$front" | grep -q '^tools:'; then no "pins tools (must inherit)"; else ok "no tools pin"; fi
    if printf '%s\n' "$front" | grep -q '^permissionMode:'; then no "pins permissionMode (must inherit)"; else ok "no permissionMode pin"; fi
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
