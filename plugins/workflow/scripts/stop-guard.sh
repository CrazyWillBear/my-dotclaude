#!/usr/bin/env bash
#
# stop-guard.sh — Stop hook: keep the session driving an /orchestrate run from ending its turn while
# only it can move the run on: a module to wait for, a conflict or queued fold with no merger at
# work, or a pick admit.sh deferred. Nothing wakes that session.
#
# The turn may end when: this session owns no run (run-env.sh claim_run — so never another session,
# nor after end-run.sh or --detach), everything left is waiting on a person, a merger runs in the
# background (the runbook runs no --wait beside one), or nothing is left.
#
# A driven (/adhoc) run is drive.sh's to move: the turn may end while its driver lives AND is one of
# this session's background tasks (only its exit wakes anyone; one left over from an earlier session
# holds the lock but wakes nobody). Without a driver, the session is told to start it again (merged but
# not yet ended counts as work left).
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

# unfinished <runid> — what would sit idle if the turn ended: every in-flight issue not waiting on a
# person (no merger is at work by now, so a conflict counts; a running check counts), and a deferred
# pick. A check with no verdict waits on a person, and so does everything queued behind it. A
# subshell: load_run sources run.env, and one broken run must not hide the others.
unfinished() (
    load_run "$1"
    inf="$(run_state in_flight)" || exit 1
    stuck="$(held_by unchecked)"
    what=""
    for n in $inf; do
        case "$(pause_state "$n")" in
            needs-human|unchecked) ;;
            fold-queued) [ -n "$stuck" ] || what+="#$n " ;;
            *) what+="#$n " ;;
        esac
    done
    [ -z "$what" ] || what+="in flight"
    [ -n "$stuck" ] || [ ! -f "$RUN_DIR/deferred" ] || what+="${what:+, }a deferred pick not yet retried"
    # end-run.sh --adhoc drops the owner last: still owned and merged means never ended.
    if [ -f "$RUN_DIR/driven" ] && [ -z "$inf" ]; then
        merged="$(run_state merged)" || exit 1
        [ -z "${merged// /}" ] || what="merged but not yet pushed"
    fi
    printf '%s' "$what"
)

REASON=""; FAILED=0
for owner in $OWNED; do
    runid="$(basename "$(dirname "$owner")")"
    dir="$(dirname "$owner")"
    # A held lock is a live driver. An input without background_tasks cannot say whose: trust it.
    if [ -f "$dir/driven" ] && ! flock -n "$dir/.driver" true; then
        jq -e --arg r "$runid" '(.background_tasks | type) != "array" or any(.background_tasks[];
            .type == "shell" and (.command // "" | contains("drive.sh") and contains($r)))' <<<"$INPUT" >/dev/null \
            || REASON+="/adhoc run $runid has a driver that is not one of this session's background tasks, so its exit wakes nobody. Stop it (pkill -f 'drive[.]sh $runid'), then start your own with run_in_background: true — bash \"$WF/drive.sh\" $runid"$'\n'
        continue
    fi
    what="$(unfinished "$runid")" || { FAILED=1; continue; }
    [ -n "$what" ] || continue
    if [ -f "$(dirname "$owner")/driven" ]; then
        REASON+="/adhoc run $runid has no driver: $what. Start it again now with run_in_background: true — bash \"$WF/drive.sh\" $runid"$'\n'
        continue
    fi
    REASON+="/orchestrate run $runid is not finished: $what. Nothing wakes you when a worker finishes, so do not end your turn: run this now, in the foreground with a 10-minute timeout — bash \"$WF/handle-report.sh\" $runid --wait"$'\n'
done
if [ -n "$REASON" ]; then jq -n --arg r "$REASON" '{decision: "block", reason: $r}'; exit 0; fi
[ "$FAILED" -eq 0 ] || die "stop-guard: could not read a run's state"
