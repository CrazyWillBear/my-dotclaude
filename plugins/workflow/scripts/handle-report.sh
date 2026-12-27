#!/usr/bin/env bash
#
# handle-report.sh — wait for the next tier module's status and act on it, by table.
#
# Usage:
#   bash handle-report.sh <runid> --wait                    # block (≤ ~4 min) for the next status
#   bash handle-report.sh <runid> --merging <N> [--again]   # a merger claims #N's conflict (--again: clear a dead one's)
#   bash handle-report.sh <runid> --merged <N>              # the merger landed issue-<N>
#   bash handle-report.sh <runid> --answer <N> <text>       # a human answered #N's question
#   bash handle-report.sh <runid> --resource <N> --env K=V…  # a human provisioned #N's resource
#   bash handle-report.sh <runid> --hold <N> [--merger-stopped] [why]  # stop #N's module and hold it; the run goes on
#   bash handle-report.sh <runid> --retry <N>               # lift #N's hold: it is admitted afresh
#   bash handle-report.sh <runid> --max <N>                 # change the run's worker cap mid-run
#   bash handle-report.sh <runid> --detach                  # stop waiting on the run (to stop the loop)
#
# --wait polls the in-flight issues (run-log.sh) that are not PAUSED on a human or a merger, every
# HANDLE_WAIT_INTERVAL (10 s) for up to HANDLE_WAIT_TIMEOUT (240 s), and acts on the first module
# that has EXITED: no live module_pid. Only then is its `status` read; a non-`done` status is
# consumed (renamed to status.acted) before it is acted on, while `done` stays (its fold is
# idempotent, so a crash mid-fold re-folds) — the worker runs
# unsandboxed and can write its run dir, so a status beside a live module is never trusted. A
# missing pid is exited too: start_module writes it under the run lock. One call at a time per run
# (run_lock).
#
#   status              action
#   done                fold it in (merge-fold.sh) → merged / conflict / queued
#   escalate <reason>   run-log `escalated`, start the module at the next tier (trivial → standard
#                       → complex) on the same worktree; past complex → held
#   needs-human <q>     PAUSE — printed for the human (--answer, or --resource for `infra:`)
#   failed <why>        held (its work salvaged to prev/issue-N-<runid>)
#   (none, pid dead)    held: the module exited without a status
#
# Then admit.sh --next refills the freed slots. Every outcome is ONE line; the caller acts only
# on: needs-human (relay to the human), conflict (spawn workflow:merger — it claims with --merging —, then --merged), and
# error:. A paused issue's needs-human / conflict line is kept in its `paused` file and re-printed
# by every --wait (and admit.sh --next) until resolved. Exit 0 except on bad usage or error:.

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

USAGE="usage: handle-report.sh <runid> --wait | --merging N [--again] | --merged N | --answer N <text> | --resource N --env K=V... | --hold N [--merger-stopped] [why] | --retry N | --max N | --detach"
[ $# -ge 2 ] || die "$USAGE"
load_run "$1"; shift
MODE="$1"; shift
if [ "$MODE" = --wait ]; then run_lock; else run_lock strict; fi
TMP="$(mktemp -d)" || die "cannot create a temp dir"
trap 'rm -rf "$TMP"' EXIT

# clean — worker-writable text (status, run.log) as one capped line with no control characters.
clean() { head -1 | cut -c1-300 | tr -d '[:cntrl:]'; }

# salvage <N> — keep a stopped module's work before a hold strands it: commit what it
# left uncommitted and point prev/issue-N-<runid> at the branch. Prints the branch name, or
# nothing when there was nothing to keep (no worker, still running, or a worktree that fails the
# containment check — the same tripwire run-issue.sh runs before its review).
salvage() {
    local n="$1" wt idx head tree snap
    wt="$(worktree_of "$n")"
    [ -d "$wt" ] && exited "$n" || return 0
    bash "$INFRA/common-git-dir.sh" --roots "$wt" >/dev/null 2>&1 || return 0
    # A repo nested in the worktree brings its own config, and git runs that config's clean
    # filters when it looks inside: the worker wrote it, so nothing here may touch it.
    # No pruning, and an unreadable directory counts as a hit: find failing is "cannot tell".
    local nested
    nested="$(find "$wt" -mindepth 2 -name .git -print -quit 2>/dev/null)" || return 0
    [ -z "$nested" ] || return 0
    local g=(git -C "$wt" -c core.fsmonitor=false -c core.hooksPath=/dev/null)
    # A committed gitlink is the path git itself walks into, readable by find or not.
    # Captured, never `| grep -q`: under pipefail grep's early exit SIGPIPEs ls-tree on a big tree.
    local tree_list
    tree_list="$("${g[@]}" ls-tree -r HEAD 2>/dev/null)" || return 0
    ! grep -q '^160000 ' <<<"$tree_list" || return 0
    [ "$("${g[@]}" symbolic-ref --short HEAD 2>/dev/null)" = "issue-$n" ] || return 0
    head="$("${g[@]}" rev-parse HEAD 2>/dev/null)" || return 0
    # Snapshot through a throwaway index: issue-N and the worktree's own index never move, so
    # a --retry that reuses the branch does not inherit a WIP commit.
    idx="$TMP/salvage-index-$n"; rm -f "$idx"
    snap="$head"
    if GIT_INDEX_FILE="$idx" "${g[@]}" read-tree HEAD >/dev/null 2>&1 \
        && GIT_INDEX_FILE="$idx" "${g[@]}" add -A >/dev/null 2>&1; then
        tree="$(GIT_INDEX_FILE="$idx" "${g[@]}" write-tree 2>/dev/null)"
        if [ -n "$tree" ] && [ "$tree" != "$("${g[@]}" rev-parse "HEAD^{tree}" 2>/dev/null)" ]; then
            snap="$("${g[@]}" -c user.name=orchestrate -c user.email=orchestrate@localhost \
                commit-tree "$tree" -p "$head" -m "WIP: salvaged from #$n by run $RUNID" 2>/dev/null 9>&-)" || snap="$head"
        fi
    fi
    rm -f "$idx"
    "${g[@]}" branch -f "prev/issue-$n-$RUNID" "$snap" >/dev/null 2>&1 && echo "prev/issue-$n-$RUNID"
}
# kept_note <N> — " (work kept on <branch>)" when a salvage saved something, else nothing.
kept_note() { local b; b="$(salvage "$1")"; [ -z "$b" ] || printf ' (work kept on %s)' "$b"; }
# hold <N> <why> — reap first: a module SIGKILLed without a status leaves its tagged claude call
# editing the worktree, which salvage would snapshot mid-edit.
hold() {
    bash "$INFRA/reap.sh" "$RUNID/$1" >/dev/null 2>&1
    runlog append "$RUNID" held "$(jq -cn --argjson n "$1" --arg why "$2" '{n: $n, why: $why}')" >/dev/null \
        || runlog_fail "$1" write
    unpause "$1"   # once held is recorded, before the salvage: a failed hold keeps its pause, to rerun
    echo "held #$1 $2$(kept_note "$1")"
}
# restore_die <why> — stop BEFORE a step's effect, with the status --wait consumed for it (CONSUMED)
# put back so the next call acts on it again.
restore_die() {
    [ -z "${CONSUMED:-}" ] || mv -f "$CONSUMED" "${CONSUMED%.acted}"
    die "$*"
}
# runlog_fail <N> <read|write> — a step that cannot use the run log.
runlog_fail() { restore_die "cannot $2 the run log — #$1 is left as it was; fix it, then call again"; }
# pause <N> <state> <line> — park #N and print <line>, kept beside the state for paused_lines.
# Temp file + rename: a crash mid-write never leaves an empty `paused` (which reads as not paused).
pause() {
    local f; f="$(issue_dir "$1")/paused"
    { printf '%s\n%s\n' "$2" "$3" >"$f.tmp" && mv -f "$f.tmp" "$f"; } 2>/dev/null \
        || restore_die "cannot pause #$1 (cannot write $f) — fix it, then call again"
    printf '%s\n' "$3"
}
unpause() { rm -f "$(issue_dir "$1")/paused"; }

# kill_worker <N> — stop the module, then reap what it left running (a backgrounded build
# outlives the group kill; reap.sh finds it by the ORCH_WORKER tag in its environment).
kill_worker() {
    local rc
    group_kill "$1"; rc=$?
    bash "$INFRA/reap.sh" "$RUNID/$1" >/dev/null 2>&1
    return "$rc"
}

# merger_holds — the issue whose conflict a merger is resolving on the orchestration branch,
# if any. While one is, nothing else may land there: a fold that arrives mid-merge is undone by
# the merger's own reset/abort (a lost merge commit, seen twice).
merger_holds() { grep -lE '^(conflict|post-fold)$' "$RUN_DIR"/issue-*/paused 2>/dev/null | head -1 | sed 's|.*/issue-\([0-9]*\)/paused|\1|'; }
# drain_folds — once the merger is done, land the folds that waited for it (one at a time: a
# conflict among them pauses the rest again).
drain_folds() {
    local f n
    for f in "$RUN_DIR"/issue-*/paused; do
        [ -f "$f" ] && [ "$(head -1 "$f")" = fold-queued ] || continue
        n="${f%/paused}"; n="${n##*/issue-}"
        [ -z "$(merger_holds)" ] || return 0
        unpause "$n"; fold "$n"
    done
}

# post_fold <N> — the repo's .orchestrate/post-fold.sh (launch commit), run in the orchestration
# worktree after a clean fold. No hook: fine. Prints the failure's last line when it fails.
post_fold() {
    local hook="$TMP/post-fold.sh"
    repo_hook post-fold "$hook" || return 0
    # fold() already checked the budget. 9>&- so a daemon the hook starts cannot keep the run
    # lock; output to a file, not a pipe it could hold open.
    (cd "$ORCH_WT" && hook_run "$(hook_timeout "${POSTFOLD_TIMEOUT:-300}")" bash "$hook" "$RUNID" "$1" "$ORCH_WT" >"$TMP/post-fold.out" 2>&1 </dev/null 9>&-) && return 0
    tail -1 "$TMP/post-fold.out" | tr -d '\n'; return 1
}

# fold <N> — land issue-<N> on the orchestration branch with plain git, or hand it to the merger.
fold() {
    local n="$1" out m
    m="$(merger_holds)"
    if [ -n "$m" ] && [ "$m" != "$n" ]; then
        pause "$n" fold-queued "queued #$n its fold waits for the merger on #$m; it lands after handle-report.sh $RUNID --merged $m"; return
    fi
    # A post-fold check that cannot finish in this call must not run after the merge and be read as a
    # failure: leave the issue as it is (still reported next call) and fold it then.
    if repo_hook post-fold "$TMP/post-fold.sh" && ! hook_fits "$(hook_timeout "${POSTFOLD_TIMEOUT:-300}")"; then
        echo "deferred #$n not enough call budget left for its post-fold check; it folds on the next call"; return
    fi
    out="$(cd "$ORCH_WT" && bash "$WF/merge-fold.sh" --allow-behind "$ORCH_BRANCH" "issue-$n" 2>&1 9>&-)"
    case "$(printf '%s\n' "$out" | awk -v b="issue-$n" '$2 == b {print $1; exit}')" in
        merged)
            local sha chk; sha="$(printf '%s\n' "$out" | awk -v b="issue-$n" '$1 == "merged" && $2 == b {print $3}')"
            # A clean git merge can still break what two branches share (two migrations that both
            # claim the next number: different files, no conflict, two heads). The repo's own
            # post-fold.sh decides; a failure goes to the merger, with the merge already committed.
            if ! chk="$(post_fold "$n")"; then
                pause "$n" post-fold "conflict #$n post-fold — issue-$n is merged into $ORCH_BRANCH (merge commit ${sha:0:7}) but the repo's post-fold check failed ($chk): spawn workflow:merger to FIX it with a new commit in $ORCH_WT (no reset; run $RUNID — it claims #$n itself with handle-report.sh $RUNID --merging $n), then: handle-report.sh $RUNID --merged $n"
                return
            fi
            # Unrecorded, the `done` status stays: the next call re-folds (idempotent) and records it.
            runlog append "$RUNID" merged "$(jq -cn --argjson n "$n" --arg s "$sha" '{n: $n, sha: $s}')" >/dev/null \
                || runlog_fail "$n" write
            unpause "$n"
            echo "merged #$n ${sha:0:7}" ;;
        conflict)
            pause "$n" conflict "conflict #$n $(printf '%s\n' "$out" | awk -v b="issue-$n" '$1 == "conflict" && $2 == b {print $3}') — spawn workflow:merger for issue-$n into $ORCH_BRANCH in $ORCH_WT (run $RUNID — it claims #$n itself with handle-report.sh $RUNID --merging $n), then: handle-report.sh $RUNID --merged $n" ;;
        *)
            hold "$n" "fold failed: $(printf '%s' "$out" | tail -1)" ;;
    esac
}

# act <N> "<status line>" — the whole state machine: one line in, one action.
act() {
    local n="$1" line="$2" from to
    case "${line%% *}" in
        done) fold "$n" ;;
        escalate)
            from="$(current_tier "$n")" || runlog_fail "$n" read
            case "$from" in
                trivial) to=standard ;;
                standard) to=complex ;;
                *) hold "$n" "failed: escalate past complex"; return ;;
            esac
            runlog append "$RUNID" escalated "$(jq -cn --argjson n "$n" --arg f "$from" --arg t "$to" --arg r "${line#escalate }" \
                '{n: $n, from: $f, to: $t, reason: $r}')" >/dev/null || {
                # An append can write its line and still report failure: put the status back only
                # when the tier did not move, or the next call escalates again and skips a tier.
                local now; now="$(current_tier "$n")" || { CONSUMED=""; runlog_fail "$n" read; }
                [ "$now" != "$from" ] || runlog_fail "$n" write
            }
            CONSUMED=""   # logged: put back now, the status would escalate a second time and skip a tier
            start_module "$n" "$to" || { hold "$n" "could not start the $to module"; return; }
            echo "escalated #$n $from→$to (${line#escalate })" ;;
        needs-human)
            pause "$n" needs-human "needs-human #$n ${line#needs-human }" ;;
        failed) hold "$n" "failed: ${line#failed }" ;;
        *) hold "$n" "unknown status: $line" ;;
    esac
}

# human_input <N> — an answer or a resource is only for an IN-FLIGHT module paused on a human: a held
# issue can still carry its pause (a --hold that died after its held record), and must not restart.
human_input() {
    local inf
    [ "$(head -1 "$(issue_dir "$1")/paused" 2>/dev/null)" = needs-human ] || die "#$1 is not waiting on a human"
    inf="$(run_state in_flight)" || exit 1
    case " $inf " in *" $1 "*) ;; *) die "#$1 is not in flight (held?) — nothing to resume" ;; esac
}

next() { bash "$WF/admit.sh" "$RUNID" --next; }

case "$MODE" in
--wait)
    [ $# -eq 0 ] || die "$USAGE"
    WAITSET=(); PAUSED=()
    claim_run
    # --merged / --hold lift the merger's pause before they drain: a call that died between left
    # queued folds no one would ever land. drain_folds does nothing while a merger holds. In-flight
    # is read AFTER it, so a fold it just landed is not acted on again in this call.
    drain_folds
    INF="$(run_state in_flight)" || exit 1
    paused_lines
    for n in $INF; do
        # An empty `paused` reads as NOT paused: acted on (a fold re-folds, an exited module is
        # held), never stranded outside the wait set.
        if [ -s "$(issue_dir "$n")/paused" ]; then PAUSED+=("#$n ($(head -1 "$(issue_dir "$n")/paused"))")
        else WAITSET+=("$n"); fi
    done
    if [ "${#WAITSET[@]}" -eq 0 ]; then
        # Waiting on a human is no reason to leave a free slot idle.
        next; [ "${#PAUSED[@]}" -eq 0 ] || echo "paused: ${PAUSED[*]}"
        exit 0
    fi
    # Leave room in this call's budget for what the status asks for: a fold's post-fold check at its
    # longest (hook_timeout's 285 s cap + hook_fits' kill grace and margin = 335 s), plus slack.
    WAIT=$(( $(budget_left) - 360 ))
    [ "$WAIT" -le "${HANDLE_WAIT_TIMEOUT:-240}" ] || WAIT="${HANDLE_WAIT_TIMEOUT:-240}"
    END=$(( $(date +%s) + WAIT ))
    while :; do
        for n in "${WAITSET[@]}"; do
            exited "$n" || continue
            d="$(issue_dir "$n")"
            # The worker can forge it: one line, capped, no control characters (no terminal escapes).
            # Consumed (renamed) before acting, so a crash mid-act cannot act on it twice — except
            # `done`: its fold is idempotent (merge-fold reports an already-merged branch as merged),
            # and a crash mid-fold must re-fold, not read as "exited without a status".
            if [ -s "$d/status" ] && [ "$(head -c 5 "$d/status")" = "done" ]; then act "$n" "$(clean <"$d/status")"
            elif [ -s "$d/status" ] && mv -f "$d/status" "$d/status.acted"; then CONSUMED="$d/status.acted"; act "$n" "$(clean <"$d/status.acted")"
            else act "$n" "failed module exited without a status: $(grep -v '^warning: ' "$d/run.log" 2>/dev/null | tail -1 | clean)"; fi
            next; exit 0
        done
        [ "$(date +%s)" -lt "$END" ] || break
        sleep "${HANDLE_WAIT_INTERVAL:-10}"
    done
    echo "waiting: $(printf '%s ' "${WAITSET[@]}" | xargs | tr ' ' ',') — call --wait again now; do not end your turn, nothing wakes you when a worker finishes" ;;
--detach)
    # The session is stopping the loop: the modules run on, stop-guard.sh lets the turn
    # end, and the next --wait claims the run again.
    [ $# -eq 0 ] || die "$USAGE"
    rm -f "$RUN_DIR/owner" || die "cannot remove $RUN_DIR/owner"
    echo "detached: run $RUNID's modules run on; --wait picks them up again" ;;
--merging)
    # The MERGER claims its conflict, under the run lock, before it touches anything: claimed (0) it
    # goes on; `claim taken` (2) it stops at once. So a second merger never works the same worktree,
    # and a lost line never strands the run (the conflict line asks for a merger until one claims it).
    # --again clears a claim, only once its merger is certainly gone — its Agent call returned without
    # landing, or the Claude Code session restarted (which kills it); the runbook holds that rule.
    # No worktree check: a killed merger's leftovers look like one at work, and the next merger
    # cleans them up itself (agents/merger.md).
    [ $# -eq 1 ] || { [ $# -eq 2 ] && [ "$2" = --again ]; } || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    f="$(issue_dir "$N")/paused"
    case "$(head -1 "$f" 2>/dev/null)" in conflict|post-fold) ;; *) die "#$N is not paused on a conflict" ;; esac
    if [ $# -eq 2 ]; then
        merging_since "$N" >/dev/null || die "no merger is recorded on #$N — spawn workflow:merger (it claims #$N itself)"
        head -2 "$f" >"$f.tmp" && mv -f "$f.tmp" "$f" || die "cannot clear the merger claim on #$N"
        echo "merger claim on #$N cleared — spawn workflow:merger now for: $(paused_line "$N")"
        exit 0
    fi
    if merging_since "$N" >/dev/null; then
        echo "claim taken: another merger claimed #$N at $(merging_since "$N") — stop now and touch nothing"; exit 2
    fi
    { head -2 "$f"; echo "merging $(date +%s)"; } >"$f.tmp" && mv -f "$f.tmp" "$f" || die "cannot record the merger claim on #$N"
    echo "merging #$N claimed — you are its merger; go on" ;;
--merged)
    [ $# -eq 1 ] || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    git -C "$ORCH_WT" merge-base --is-ancestor "issue-$N" HEAD 2>/dev/null \
        || die "issue-$N is not merged into $ORCH_BRANCH yet"
    ! fold_reverted "$N" || die "issue-$N's fold into $ORCH_BRANCH was reverted — it has not landed; run --hold $N --merger-stopped"
    runlog append "$RUNID" merged "$(jq -cn --argjson n "$N" --arg s "$(git -C "$ORCH_WT" rev-parse HEAD)" '{n: $n, sha: $s}')" >/dev/null \
        || die "cannot write the run log — #$N not recorded merged; run --merged $N again"
    unpause "$N"
    echo "merged #$N $(git -C "$ORCH_WT" rev-parse --short=7 HEAD)"
    drain_folds
    next ;;
--answer)
    [ $# -eq 2 ] || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    [ -n "${2//[[:space:]]/}" ] || die "the answer is empty"
    human_input "$N"
    unpause "$N"
    start_module "$N" --resume "$2" || die "could not resume #$N"
    echo "resumed #$N" ;;
--resource)
    [ $# -ge 3 ] || die "$USAGE"
    N="${1#\#}"; shift; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    PAIRS=()
    while [ $# -gt 0 ]; do
        [ "$1" = --env ] && [ $# -ge 2 ] || die "$USAGE"
        PAIRS+=("$2"); shift 2
    done
    bash "$INFRA/env-pairs.sh" "${PAIRS[@]}" || exit 1
    human_input "$N"
    ( umask 077; printf '%s\0' "${PAIRS[@]}" >"$(issue_dir "$N")/env" ) || die "cannot store the pairs"
    unpause "$N"
    # Names only: a value never leaves the 0600 env file (run-issue.sh exports it to the implementer).
    NAMES="$(for p in "${PAIRS[@]}"; do printf '%s\n' "${p%%=*}"; done | paste -sd, -)"
    start_module "$N" --resume "Provisioned: $NAMES are now set in your environment. Continue." || die "could not resume #$N"
    echo "resumed #$N with $NAMES" ;;
--hold)
    # Drop one in-flight issue without ending the run: a module paused on `needs-human infra:` (or
    # anything else the human will not fix now) otherwise pins its slot and its dependents.
    # Its work is salvaged to prev/issue-N-<runid>; --retry N admits it afresh later.
    [ $# -ge 1 ] || die "$USAGE"
    N="${1#\#}"; shift; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    INF="$(run_state in_flight)" && HELD="$(run_state held)" || exit 1
    case " $INF " in
        *" $N "*) ;;
        *)  # Held, but a --hold that died after its held record left the pause: finish that one.
            case " $HELD " in *" $N "*) [ -f "$(issue_dir "$N")/paused" ] ;; *) false ;; esac \
                || die "#$N is not in flight"
            unpause "$N"; echo "held #$N (its leftover pause lifted)"
            drain_folds; next; exit 0 ;;
    esac
    # A merger that claimed #N may still be working the orchestration worktree: lifting its pause
    # would let other folds land under it. Only once its Agent call returned (a conflict-stop
    # included) or the session restarted does the operator say --merger-stopped.
    if [ "${1:-}" = --merger-stopped ]; then shift
    elif merging_since "$N" >/dev/null; then
        die "a merger claimed #$N and may still be working — only once its Agent call returned (or the session restarted): --hold $N --merger-stopped"
    fi
    kill_worker "$N" || die "could not stop #$N's module"
    hold "$N" "${*:-held by the operator}"
    drain_folds
    next ;;
--retry)
    # A hold is the run's judgment, not the issue's: once its cause is fixed (a stale branch
    # deleted, a prerequisite landed) this lifts it. A retry is a FRESH admission, so the old
    # module's run dir (status, review ledger) is kept aside, not reused; only the human's
    # provisioned env pairs carry over. The worktree and branch are reused by admit.sh.
    [ $# -eq 1 ] || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    HELD="$(run_state held)" || exit 1
    case " $HELD " in *" $N "*) ;; *) die "#$N is not held" ;; esac
    # Folded, then undone by a merger's revert: git counts issue-N's old commits as already merged,
    # so rebuilding on that branch would fold only the new ones and log the whole slice merged.
    # Only while issue-N predates its newest fold: a branch cut from the run branch afterwards
    # already carries the revert.
    if fold_sha "$N" >/dev/null; then
        die "#$N was folded into $ORCH_BRANCH and then reverted — retrying on its branch would re-fold only new commits. Delete issue-$N and its worktree so it rebuilds from the run branch, then --retry $N"
    fi
    kill_worker "$N" || die "could not stop #$N's module"
    d="$(issue_dir "$N")"
    if [ -d "$d" ]; then
        old="$d.held-$(date +%s)-$$"
        mv "$d" "$old" || die "cannot set #$N's run dir aside"
        mkdir -p "$d" || die "cannot recreate $d"
        [ ! -f "$old/env" ] || cp -p "$old/env" "$d/env" || die "cannot carry #$N's env over"
    fi
    runlog append "$RUNID" released "{\"n\":$N}" >/dev/null || die "cannot write the run log — #$N is still held; run --retry $N again"
    echo "released #$N"
    next ;;
--max)
    [ $# -eq 1 ] || die "$USAGE"
    case "$1" in ''|0|*[!0-9]*) die "--max must be a number of 1 or more, got '$1'" ;; esac
    sed "s/^MAX=.*/MAX=$1/" "$RUN_DIR/run.env" >"$RUN_DIR/run.env.tmp" \
        && mv -f "$RUN_DIR/run.env.tmp" "$RUN_DIR/run.env" || die "cannot rewrite $RUN_DIR/run.env"
    echo "max $1 (was $MAX)"
    # A lower cap stops new admissions and lets what runs finish; a higher one fills at once.
    next ;;
*) die "$USAGE" ;;
esac
