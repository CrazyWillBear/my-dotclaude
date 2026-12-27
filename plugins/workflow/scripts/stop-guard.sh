#!/usr/bin/env bash
#
# stop-guard.sh — Stop hook: keep the session driving an /orchestrate run from ending its turn while
# a module --wait would act on is in flight. Nothing wakes that session when a worker finishes.
#
# The turn may end when: this session owns no run (run-env.sh claim_run — so never another session,
# nor after end-run.sh or --detach), nothing is in flight, everything in flight is paused on a human
# or a merger, or a merger runs in the background (the runbook runs no --wait beside one).
#
# Blocks with {"decision":"block"} on stdout, exit 0. A failure exits non-zero and hooks.json turns
# that into 1 (never 2, which would block): the turn ends and the user is told.
# Claude Code overrides a Stop hook after 8 blocks in a row, but a tool call resets the count, so
# a session that runs the --wait it is handed is never cut off.

set -uo pipefail

INPUT="$(cat)"
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

# No claimed run anywhere: most sessions, on every turn. Leave before needing jq or anything else.
compgen -G "$RUNROOT/*/owner" >/dev/null || exit 0
SID="$(jq -er .session_id <<<"$INPUT")" || die "no session_id in the hook input"
OWNED="$(grep -lxF -- "$SID" "$RUNROOT"/*/owner)"
[ -n "$OWNED" ] || exit 0
! jq -e '[.background_tasks[]? | select(.type == "subagent" and (.agent_type // "" | endswith("merger")))] | length > 0' \
    <<<"$INPUT" >/dev/null || exit 0

# waitable <runid> — the issues --wait would wait on, as `#12 #13`. A subshell: load_run sources
# run.env, and one broken run must not hide the others.
waitable() (
    load_run "$1"
    inf="$(run_state in_flight)" || exit 1
    # shellcheck disable=SC2086
    split_inflight $inf
    # A fold queued behind a merger that is gone (a --merged / --hold that died mid-drain) is not
    # waiting on anyone: --wait drains it before it builds its wait set, so it counts here.
    if [ -z "$(merger_holds)" ]; then
        for n in $inf; do
            [ "$(head -1 "$(issue_dir "$n")/paused" 2>/dev/null)" != fold-queued ] || WAITSET+=("$n")
        done
    fi
    [ "${#WAITSET[@]}" -eq 0 ] || printf '#%s ' "${WAITSET[@]}"
)

REASON=""; FAILED=0
for owner in $OWNED; do
    runid="$(basename "$(dirname "$owner")")"
    issues="$(waitable "$runid")" || { FAILED=1; continue; }
    [ -n "$issues" ] || continue
    REASON+="/orchestrate run $runid still has ${issues}in flight. Nothing wakes you when a worker finishes, so do not end your turn: run this now, in the foreground with a 10-minute timeout — bash \"$WF/handle-report.sh\" $runid --wait"$'\n'
done
if [ -n "$REASON" ]; then jq -n --arg r "$REASON" '{decision: "block", reason: $r}'; exit 0; fi
[ "$FAILED" -eq 0 ] || die "stop-guard: could not read a run's state"
