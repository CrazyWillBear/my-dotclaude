#!/usr/bin/env bash
#
# drive.sh — drive a one-issue (/adhoc) run without the session: repeat handle-report.sh --wait until
# something needs a person or the merger, then exit; once the issue has merged, end the run.
#
# Usage: bash drive.sh <runid>
#
# Run it in the BACKGROUND: its exit is what wakes the session. The modules are detached, so a driver
# that dies loses nothing: run it again. One driver per run (an flock on <run dir>/.driver, which
# stop-guard.sh reads to tell a live one). <run dir>/driven marks the run as driven.
#
# It exits
#   0  after end-run.sh (the issue merged); or on a line to act on (needs-human, conflict, unchecked,
#      merging, an unreadable pause); or on a held issue / nothing admissible
#   1  on `error:`, a failed call, or a run that already has a driver

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

[ $# -eq 1 ] || die "usage: drive.sh <runid>"
load_run "$1"
exec 8>"$RUN_DIR/.driver" || die "cannot open $RUN_DIR/.driver"
flock -n 8 || die "run $RUNID already has a driver"
: >"$RUN_DIR/driven" || die "cannot mark run $RUNID as driven"

# No session is inside the run's worktree, so worktree-gc.sh would take it for garbage while the branch
# has no commits yet; git refuses to remove a locked one. end-run.sh --adhoc unlocks it. Fails only
# when already locked (a restart).
[ -z "${ORCH_WT:-}" ] || git -C "$BASE_REPO" worktree lock --reason "run $RUNID" "$ORCH_WT" >/dev/null 2>&1

# ended — end-run.sh --adhoc finished this run (an earlier driver's, or one still running when this one
# started): say how, and touch it no further. Its worktree is gone.
ended() {
    [ -f "$RUN_DIR/ended" ] || return 0
    echo "drive: run $RUNID already ended"; tr -d '\r\033' <"$RUN_DIR/ended"
    rm -f "$RUN_DIR/owner"
    exit 0
}

# 8>&- on every child, inside the $(...) too: neither a module it starts nor a wait that outlives a
# killed driver may keep its lock.
while :; do
    ended
    OUT="$(exec 8>&-; bash "$WF/handle-report.sh" "$RUNID" --wait 2>&1)"; RC=$?
    printf '%s\n' "$OUT" | grep -v '^waiting: '
    [ "$RC" -eq 0 ] || exit 1
    ! grep -q '^error: ' <<<"$OUT" || exit 1
    # `paused: #N` alone: the pause's stored line is unreadable, and --wait would return at once forever.
    ! grep -qE '^((needs-human|conflict|unchecked|merging) |paused: #)' <<<"$OUT" || exit 0
    INF="$(run_state in_flight)" || exit 1
    [ -z "${INF// /}" ] || continue
    # Nothing in flight: a pick not yet admitted is waited out, anything else is the end.
    [ ! -f "$RUN_DIR/deferred" ] || continue
    ! grep -q '^waiting: ' <<<"$OUT" || continue
    MERGED="$(run_state merged)" || exit 1
    if [ -n "${MERGED// /}" ]; then
        ended
        # Not exec: the lock stays held, so stop-guard.sh sees a live driver until the run is ended.
        bash "$WF/end-run.sh" "$RUNID" --adhoc 8>&-
        exit
    fi
    HELD="$(run_state held)" || exit 1
    for n in $HELD; do
        echo "drive: #$n is held. Retry: bash \"$WF/handle-report.sh\" $RUNID --retry $n, then drive.sh again. Give up: bash \"$WF/end-run.sh\" $RUNID --adhoc"
    done
    exit 0
done
