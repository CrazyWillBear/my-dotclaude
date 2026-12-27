#!/usr/bin/env bash
#
# wrap-up.sh — PostToolUse hook for a time-limited reviewer (follow-up.sh passes it by --settings):
# after the first tool call past <epoch>, tell the session once to finish and report.
#
# Usage: wrap-up.sh <epoch-seconds> <marker-dir>     (<marker-dir> is created when it has been told)

set -uo pipefail
cat >/dev/null   # the hook input is not needed
[ "$(date +%s)" -ge "$1" ] || exit 0
mkdir "$2" 2>/dev/null || exit 0
jq -n '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext:
    "You are almost out of time: this review is stopped, and lost, in about two minutes. Wrap up now. Start no new line of inquiry, and output your findings so far in the exact shape you were given."}}'
