#!/usr/bin/env bash
#
# handle-report.sh — wait for the next tier module's status and act on it, by table.
#
# Usage:
#   bash handle-report.sh <runid> --wait                    # block (≤ ~4 min) for the next status
#   bash handle-report.sh <runid> --merging <N>             # record a merger on #N's conflict, then spawn it
#   bash handle-report.sh <runid> --merged <N>              # the merger landed issue-<N>
#   bash handle-report.sh <runid> --answer <N> <text>       # a human answered #N's question
#   bash handle-report.sh <runid> --resource <N> --env K=V…  # a human provisioned #N's resource
#   bash handle-report.sh <runid> --hold <N> [why]          # stop #N's module and hold it; the run goes on
#   bash handle-report.sh <runid> --retry <N>               # lift #N's hold: it is admitted afresh
#   bash handle-report.sh <runid> --max <N>                 # change the run's worker cap mid-run
#   bash handle-report.sh <runid> --merge-base              # merge the launch branch's upstream into the run branch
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
# on: needs-human (relay to the human), conflict (--merging, then spawn workflow:merger, then --merged), and
# error:. A paused issue's needs-human / conflict line is kept in its `paused` file and re-printed
# by every --wait (and admit.sh --next) until resolved. Exit 0 except on bad usage or error:.

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

USAGE="usage: handle-report.sh <runid> --wait | --merging N | --merged N | --answer N <text> | --resource N --env K=V... | --hold N [why] | --retry N | --max N | --merge-base"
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
                commit-tree "$tree" -p "$head" -m "WIP: salvaged from #$n by run $RUNID" 2>/dev/null)" || snap="$head"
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
                pause "$n" post-fold "conflict #$n post-fold — issue-$n is merged into $ORCH_BRANCH (merge commit ${sha:0:7}) but the repo's post-fold check failed ($chk): run handle-report.sh $RUNID --merging $n, then spawn workflow:merger to FIX it with a new commit in $ORCH_WT (no reset), then: handle-report.sh $RUNID --merged $n"
                return
            fi
            # Unrecorded, the `done` status stays: the next call re-folds (idempotent) and records it.
            runlog append "$RUNID" merged "$(jq -cn --argjson n "$n" --arg s "$sha" '{n: $n, sha: $s}')" >/dev/null \
                || runlog_fail "$n" write
            unpause "$n"
            echo "merged #$n ${sha:0:7}" ;;
        conflict)
            pause "$n" conflict "conflict #$n $(printf '%s\n' "$out" | awk -v b="issue-$n" '$1 == "conflict" && $2 == b {print $3}') — run handle-report.sh $RUNID --merging $n, then spawn workflow:merger for issue-$n into $ORCH_BRANCH in $ORCH_WT, then: handle-report.sh $RUNID --merged $n" ;;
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
                '{n: $n, from: $f, to: $t, reason: $r}')" >/dev/null || runlog_fail "$n" write
            CONSUMED=""   # logged: put back now, the status would escalate a second time and skip a tier
            start_module "$n" "$to" || { hold "$n" "could not start the $to module"; return; }
            echo "escalated #$n $from→$to (${line#escalate })" ;;
        needs-human)
            pause "$n" needs-human "needs-human #$n ${line#needs-human }" ;;
        failed) hold "$n" "failed: ${line#failed }" ;;
        *) hold "$n" "unknown status: $line" ;;
    esac
}

# human_input <N> — an answer or a resource is only for a module paused on a human.
human_input() { [ "$(head -1 "$(issue_dir "$1")/paused" 2>/dev/null)" = needs-human ] || die "#$1 is not waiting on a human"; }

next() { bash "$WF/admit.sh" "$RUNID" --next; }

case "$MODE" in
--wait)
    [ $# -eq 0 ] || die "$USAGE"
    WAITSET=(); PAUSED=()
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
            else act "$n" "failed module exited without a status: $(tail -1 "$d/run.log" 2>/dev/null | clean)"; fi
            next; exit 0
        done
        [ "$(date +%s)" -lt "$END" ] || break
        sleep "${HANDLE_WAIT_INTERVAL:-10}"
    done
    echo "waiting: $(printf '%s ' "${WAITSET[@]}" | xargs | tr ' ' ',')" ;;
--merging)
    # Recorded BEFORE the merger is spawned: every re-print then names the running merger instead of
    # asking for one, so a repeat (or a model that lost track) never starts a second in the same worktree.
    [ $# -eq 1 ] || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    f="$(issue_dir "$N")/paused"
    case "$(head -1 "$f" 2>/dev/null)" in conflict|post-fold) ;; *) die "#$N is not paused on a conflict" ;; esac
    if [ "$(sed -n 3p "$f")" = merging ]; then merging_line "$N"; exit 0; fi
    { head -2 "$f"; echo merging; } >"$f.tmp" && mv -f "$f.tmp" "$f" || die "cannot record the merger on #$N"
    echo "merging #$N recorded — spawn workflow:merger now (pass it #$N's conflict line), then --merged $N (or --hold $N) when it returns" ;;
--merged)
    [ $# -eq 1 ] || die "$USAGE"
    N="${1#\#}"; case "$N" in ''|*[!0-9]*) die "issue must be a number" ;; esac
    git -C "$ORCH_WT" merge-base --is-ancestor "issue-$N" HEAD 2>/dev/null \
        || die "issue-$N is not merged into $ORCH_BRANCH yet"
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
    INF="$(run_state in_flight)" || exit 1
    case " $INF " in *" $N "*) ;; *) die "#$N is not in flight" ;; esac
    kill_worker "$N" || die "could not stop #$N's module"
    hold "$N" "${*:-held by the operator}"
    unpause "$N"   # only once the hold is recorded: a failed one leaves the pause, and --hold can rerun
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
    fold_sha="$(git -C "$ORCH_WT" log --first-parent -1 --format=%H --grep="^Merge branch 'issue-$N'" "$BASE_SHA..$ORCH_BRANCH" 2>/dev/null)"
    if [ -n "$fold_sha" ] && git -C "$BASE_REPO" show-ref --verify --quiet "refs/heads/issue-$N" \
        && ! git -C "$BASE_REPO" merge-base --is-ancestor "$fold_sha" "issue-$N" 2>/dev/null; then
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
--merge-base)
    # After `note: blocker #B closed`: its code is on the launch branch (its upstream, fetched) but
    # not the run branch. Under the run lock and never beside a merger, so it cannot race a fold or a
    # merger's own merge; a conflict is aborted, never left half-merged in the orchestration worktree.
    [ $# -eq 0 ] || die "$USAGE"
    m="$(merger_holds)"
    [ -z "$m" ] || die "a merger is working on #$m's conflict in $ORCH_WT — run --merge-base after --merged $m (or --hold $m)"
    UP="$(git -C "$BASE_REPO" rev-parse --abbrev-ref --symbolic-full-name "$BASE_BRANCH@{upstream}" 2>/dev/null)" || UP=""
    if [ -n "$UP" ]; then
        git -C "$ORCH_WT" fetch -q "$(git -C "$BASE_REPO" config "branch.$BASE_BRANCH.remote")" >"$TMP/fetch.out" 2>&1 \
            || die "cannot fetch $UP: $(tail -1 "$TMP/fetch.out")"
    fi
    if ! git -C "$ORCH_WT" merge -q --no-edit "${UP:-$BASE_BRANCH}" >"$TMP/merge.out" 2>&1; then
        git -C "$ORCH_WT" merge --abort >/dev/null 2>&1
        die "base merge conflicts — merging ${UP:-$BASE_BRANCH} into $ORCH_BRANCH failed ($(tail -1 "$TMP/merge.out")); aborted, $ORCH_BRANCH unchanged. Stop and tell the user"
    fi
    echo "base-merged ${UP:-$BASE_BRANCH} into $ORCH_BRANCH $(git -C "$ORCH_WT" rev-parse --short=7 HEAD)"
    next ;;
*) die "$USAGE" ;;
esac
