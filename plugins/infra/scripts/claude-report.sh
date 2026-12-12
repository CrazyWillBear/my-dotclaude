#!/usr/bin/env bash
#
# claude-report.sh — turn a claude worker's stream into the run dir's report file.
#
# Usage: bash claude-report.sh <rundir> [byte-offset]
#
# A codex worker writes last-message.txt itself (`-o`). A `claude -p` worker has no such
# flag: its schema'd report is the `structured_output` of the last `result` event that HAS
# one. One process can emit many result events — a background task or Monitor wakes the
# worker after it reported, and it ends that wake on plain text — so the last result alone
# is not the report. A resume appends a new turn to the same log, so worker-resume.sh
# passes the log's size before the turn as <byte-offset>, and only events after it count:
# a resumed turn that reported nothing must not reuse the previous turn's report.
# This writes that object to last-message.txt, so everything downstream —
# session-status.sh, worker-report.sh, escalate.sh and the wrapper's review gate — reads
# one file for both backends.
#
# Writes nothing when there is no report (a crash, or a result with no structured output):
# an ABSENT file is what sends worker-report.sh down its "no report" path, and a guessed
# one would read as a real outcome. Always exits 0.

RUNDIR="${1:-}"
OFFSET="${2:-0}"
case "$OFFSET" in ''|*[!0-9]*) OFFSET=0 ;; esac
[ -n "$RUNDIR" ] && [ -f "$RUNDIR/events.jsonl" ] || exit 0
[ -s "$RUNDIR/last-message.txt" ] && exit 0
REPORT="$(tail -c +"$((OFFSET + 1))" "$RUNDIR/events.jsonl" \
    | jq -cR 'fromjson? | select(type == "object" and .type == "result") | .structured_output // empty' \
        2>/dev/null | tail -1)"
[ -z "$REPORT" ] || printf '%s\n' "$REPORT" >"$RUNDIR/last-message.txt"
exit 0
