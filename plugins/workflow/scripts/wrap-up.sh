#!/usr/bin/env bash
#
# wrap-up.sh — PostToolUse hook for a time-limited reviewer (follow-up.sh passes it by --settings):
# after the first tool call past <epoch>, tell the session once to finish and report.
#
# Usage: wrap-up.sh <epoch-seconds> <marker-dir> <minutes-left>
#   <marker-dir> is created when it has been told; <minutes-left> is what the message says remains.

set -uo pipefail
cat >/dev/null   # the hook input is not needed
[ "$(date +%s)" -ge "$1" ] || exit 0
mkdir "$2" 2>/dev/null || exit 0
jq -n --arg left "$3" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext:
    "Wrap up soon: this review is stopped, and lost, in about \($left) minutes. Finish what you are checking, start no new line of inquiry, and output your findings so far in the exact shape you were given."}}'
