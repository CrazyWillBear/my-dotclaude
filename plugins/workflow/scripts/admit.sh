#!/usr/bin/env bash
#
# admit.sh — admit scoped issues into a launched /orchestrate run.
#
# Usage:
#   bash admit.sh <runid> <N>        # admit one issue (refused when in flight, merged or held)
#   bash admit.sh <runid> --next     # fill every free slot
#
# Admitting an issue: cut its worktree (`issue-<N>` off the orchestration branch, at
# <repo>/.worktrees/<runid>/issue-<N>), then start its tier module DETACHED (start_module:
# run-issue.sh at the issue's tier label, any tier — planning happens inside the module) and
# log run-log `admitted`.
#
# One call at a time per run (run_lock). An existing issue-<N> worktree is reused; an
# existing issue-<N> BRANCH is reused only when it grew from this run's base — a stale one
# from an earlier run is held, never built on.
#
# A module starts only after the repo's .orchestrate/provision.sh (if it has one) ran: see provision().
#
# --next first refreshes blocker states (refresh-blockers.sh), then reads merged / held /
# in-flight from run-log.sh and asks ready.sh what is admissible; readiness is never computed here.
#
# Output, one line per outcome:
#   admitted #N tier=<t>      held #N <why>      deferred #N <why>
# then exactly one of:
#   in-flight: 12,13            something is running
#   waiting: <why>              nothing running yet, but call again
#   nothing-to-do: <why>        nothing running and nothing admissible (ready.sh's reason)
#   error: <why>                ready.sh's unexplained empty — stop and report (exit 1)

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

[ $# -eq 2 ] || die "usage: admit.sh <runid> <N> | admit.sh <runid> --next"
load_run "$1"
NESTED="${ORCH_LOCKED:-}"   # called by handle-report.sh, which already re-printed the paused lines
run_lock
TMP="$(mktemp -d)" || die "cannot create a temp dir"
trap 'rm -rf "${TMP:?}"' EXIT

hold() {
    runlog append "$RUNID" held "$(jq -cn --argjson n "$1" --arg why "$2" '{n: $n, why: $why}')" >/dev/null \
        || die "cannot write the run log — #$1 not held ($2)"
    echo "held #$1 $2"
}

# prepare <N> — validate and cut (or reuse) the worktree. Prints a held line on failure.
prepare() {
    local n="$1" wt
    [ -n "$(tier_of "$n")" ] || { hold "$n" "no tier in the graph (not in scope?)"; return 1; }
    wt="$(worktree_of "$n")"
    if [ "$(safe_git "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "issue-$n" ]; then return 0; fi
    if git -C "$BASE_REPO" show-ref --verify --quiet "refs/heads/issue-$n"; then
        git -C "$BASE_REPO" merge-base --is-ancestor "$BASE_SHA" "issue-$n" 2>/dev/null \
            || { hold "$n" "a stale issue-$n branch from an earlier run exists — move it aside (git branch -m issue-$n prev/issue-$n-old), then run handle-report.sh $RUNID --retry $n"; return 1; }
        git -C "$BASE_REPO" worktree add -q "$wt" "issue-$n" >/dev/null 2>"$TMP/wt-$n.err" 9>&-
    else
        git -C "$BASE_REPO" worktree add -q -b "issue-$n" "$wt" "$ORCH_BRANCH" >/dev/null 2>"$TMP/wt-$n.err" 9>&-
    fi || { hold "$n" "worktree: $(tail -1 "$TMP/wt-$n.err")"; return 1; }
}

# provision <N> — run the repo's .orchestrate/provision.sh (if any) BEFORE the module starts, so the
# worker's tests find their DBs/Redis/S3 on its first call. Its stdout is NAME=VALUE lines (the same
# pairs `--resource` stores; values are never printed or logged). Skipped when the issue already
# has env (a retry, or a human's --resource). Fails (→ held) on a non-zero exit or a bad pair.
provision() {
    local n="$1" hook="$TMP/provision.sh" line pairs=() t
    repo_hook provision "$hook" || return 0
    [ ! -f "$(issue_dir "$n")/env" ] || return 0
    # Whole timeout inside this call's budget, or defer (2): a hook that outlives the call loses its
    # output lines. Output goes to a file, not a pipe a daemon the hook starts could hold open.
    t="$(hook_timeout "${PROVISION_TIMEOUT:-300}")"
    hook_fits "$t" || return 2
    mkdir -p "$(issue_dir "$n")"
    (cd "$BASE_REPO" && hook_run "$t" bash "$hook" "$RUNID" "$n" "$(worktree_of "$n")" >"$TMP/prov-$n.out" 2>"$TMP/prov-$n.err" </dev/null 9>&-) \
        || { echo "provision.sh failed: $(tail -1 "$TMP/prov-$n.err")" >&2; return 1; }
    while IFS= read -r line; do [ -z "$line" ] || pairs+=("$line"); done <"$TMP/prov-$n.out"
    [ "${#pairs[@]}" -gt 0 ] || return 0
    # Never echo env-pairs.sh's complaint: for a stray stdout line it quotes the text before the first `=`.
    bash "$INFRA/env-pairs.sh" "${pairs[@]}" >/dev/null 2>&1 \
        || { echo "provision.sh printed a line that is not a valid NAME=VALUE pair (its stdout is reserved for pairs)" >&2; return 1; }
    ( umask 077; printf '%s\0' "${pairs[@]}" >"$(issue_dir "$n")/env" ) || { echo "cannot store the pairs" >&2; return 1; }
}

# start <N> — prepare, then start the module. 0 started, 1 held instead (a held pick must not use
# up a slot), 2 deferred.
start() {
    local n="$1" rc tier to
    prepare "$n" || return
    # The run branch moves while other issues fold: a clean reused worktree catches up here so the
    # worker never needs `git merge` (its permission layer denies it). Diverged/dirty: left alone.
    safe_git "$(worktree_of "$n")" merge -q --ff-only "$ORCH_BRANCH" >/dev/null 2>&1 || :
    provision "$n" 2>"$TMP/prov-$n.msg"; rc=$?
    # Recorded until a --next pass retries it: stop-guard.sh keeps the session on the run meanwhile.
    [ "$rc" -ne 2 ] || { : >"$RUN_DIR/deferred"; echo "deferred #$n no time left in this call to provision its env; admitted on the next pass"; return 2; }
    [ "$rc" -eq 0 ] || { hold "$n" "$(tail -1 "$TMP/prov-$n.msg")"; return 1; }
    tier="$(tier_of "$n")"; to=""
    # A carried-over unreviewed build keeps the tier that built it (and so its reviewer).
    if [ -f "$(issue_dir "$n")/built" ]; then
        tier="$(current_tier "$n")" || die "cannot read the run log — #$n was not started"
        to=",\"to\":\"$tier\""
    fi
    # Write-ahead: `admitted` before the module starts. A crash between the two leaves an in-flight
    # issue with no module, which --wait holds; the other order could admit it twice.
    runlog append "$RUNID" admitted "{\"n\":$n,\"tier\":\"$tier\"$to}" >/dev/null \
        || die "cannot write the run log — #$n was not started"
    start_module "$n" "$tier" 2>"$TMP/start-$n.err" \
        || { hold "$n" "module failed to start: $(tail -1 "$TMP/start-$n.err")"; return 1; }
    echo "admitted #$n tier=$tier"
}

final_line() {
    local f
    f="$(run_state in_flight)" || exit 1
    f="$(xargs <<<"$f")"
    [ -n "$f" ] || return 1
    echo "in-flight: ${f// /,}"
}

[ -n "$NESTED" ] || [ "$2" != --next ] || paused_lines

# A fold whose post-fold check has not passed (running, failed, or no verdict) is committed on the run
# branch all the same: no new worktree or fast-forward may start from that tree meanwhile.
PF="$(held_by 'post-fold|checking|unchecked')"
# A merger commits before it runs its done-check: a conflict with commits above check.base is as
# unpassed as the rest. (An uncommitted conflict leaves the tip alone and admission goes on.)
C="$(held_by conflict)"
if [ -z "$PF" ] && [ -n "$C" ]; then
    { B="$(check_base "$C")" && [ "$(git -C "$ORCH_WT" rev-parse HEAD)" = "$B" ]; } || PF="$C"
fi

if [ -n "$PF" ]; then
    case "$(pause_state "$PF")" in
        post-fold) WHAT="fix is pending" ;;
        conflict) WHAT="merge is committed and has not passed" ;;
        *) WHAT="check has not passed" ;;
    esac
    echo "paused: no new work while #$PF's post-fold $WHAT (see its line above)"
    final_line || echo "waiting: the post-fold $WHAT on #$PF"
    exit 0
fi

if [ "$2" != --next ]; then
    N="${2#\#}"
    case "$N" in ''|*[!0-9]*) die "issue must be a number, got '$2'" ;; esac
    INF="$(run_state in_flight)" && MRG="$(run_state merged)" && HELD="$(run_state held)" || exit 1
    case " $INF $MRG " in
        *" $N "*) die "#$N is already admitted" ;;
    esac
    case " $HELD " in
        *" $N "*) die "#$N is held — lift it with handle-report.sh $RUNID --retry $N" ;;
    esac
    start "$N"
    final_line
    exit 0
fi

# Blockers can close mid-run. Said once, when it happens: their code is on the base branch, not on
# the run branch, so their dependents are not admitted in this run (ready.sh) — a relaunch builds
# them on a base that has it, once this run's PR is merged and the base pulled (earlier, it would
# rebuild this run's still-open slices). The run never merges the base into the run branch.
for b in $(bash "$WF/refresh-blockers.sh" "$GRAPH" "$BASE_REPO" 2>/dev/null | sed -n 's/^blocker-closed #//p'); do
    deps="$(jq -r --argjson b "$b" '[.issues[] | select(.state == "open" and ((.blockedBy // []) | index($b))) | "#\(.n)"] | join(", ")' "$GRAPH")"
    echo "note: blocker #$b closed after launch — its code is on $BASE_BRANCH but not on $ORCH_BRANCH, so its dependents (${deps:-none}) are not admitted in this run: they wait for a relaunch after this run's PR is merged and $BASE_BRANCH pulled"
done
INF="$(run_state in_flight)" && MRG="$(run_state merged)" && HELD="$(run_state held)" || exit 1
ARGS=()
for n in $MRG;  do ARGS+=(--merged "$n"); done
for n in $HELD; do ARGS+=(--held "$n"); done
for n in $INF;  do ARGS+=(--in-flight "$n"); done
[ -z "${SKIP_UNKNOWN:-}" ] || ARGS+=(--skip-unknown)
READY="$(bash "$WF/ready.sh" "$GRAPH" ${ARGS[@]+"${ARGS[@]}"} 2>"$TMP/ready.err")"; RC=$?
WHY="$(head -1 "$TMP/ready.err")"
if [ "$RC" -ne 0 ]; then
    final_line
    echo "${WHY:-error: ready.sh failed}"
    exit 1
fi

BUSY=0; DEFERRED=0
for n in $INF; do BUSY=$((BUSY + 1)); done
for n in $READY; do
    [ "$BUSY" -lt "$MAX" ] || break
    start "$n"; rc=$?
    [ "$rc" -ne 0 ] || BUSY=$((BUSY + 1))
    [ "$rc" -ne 2 ] || DEFERRED=1
done
# Cleared only after the pass: a call killed mid-retry leaves the record for the next one.
[ "$DEFERRED" -eq 1 ] || rm -f "$RUN_DIR/deferred"
# Every pick held and nothing running: the next pass sees them held and may find others.
# It terminates — each pass holds at least one more issue or starts one. A DEFERRED pick does
# neither (the call's budget did not change), so that case stops and waits for a fresh call.
if ! final_line; then
    if [ "$DEFERRED" -eq 1 ]; then
        echo "waiting: a pick was deferred for lack of call budget — call handle-report.sh $RUNID --wait (or admit.sh --next) again"
    else
        if [ -n "$READY" ]; then
            rm -rf "${TMP:?}"
            exec bash "$0" "$RUNID" --next
        fi
        echo "${WHY:-nothing-to-do: nothing admissible}"
    fi
fi
