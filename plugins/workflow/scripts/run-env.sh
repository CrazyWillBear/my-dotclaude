#!/usr/bin/env bash
#
# run-env.sh — SOURCED by launch.sh, admit.sh, handle-report.sh, end-run.sh, run-issue.sh,
# drive.sh, follow-up.sh, with-env.sh, stop-guard.sh and post-check.sh. Not run.
#
# A run's state crosses many separate Bash calls, and a model carrying it between them is
# the arithmetic this design keeps out of prose. So launch.sh writes it ONCE to
# <runroot>/<runid>/run.env and every later script takes only the runid. Per-issue state
# comes from the run dir run-issue.sh writes (status, pid, env) and from run-log.sh,
# never from the model's memory.
#
# Seams (env): ORCH_INFRA (infra's scripts; overrides everything. Default: a loaded run's INFRA_PIN,
# else this plugin's sibling infra, else the ~/.claude/kit/infra link),
# ORCH_RUN_ROOT (the run root), CLAUDE_BOX_ROOT (as link-kit.sh).

die() { echo "error: $*" >&2; exit 1; }

WF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Infra from this workflow plugin's own install, so the pair always matches: plugins/infra beside it
# in a checkout, the same-version cache/<mkt>/infra/<ver> in a marketplace install. The shared kit
# link is only the fallback — any session's SessionStart relinks it.
sibling_infra() {
    local p
    for p in "$WF/../../infra/scripts" "$WF/../../../infra/$(basename "$(dirname "$WF")")/scripts"; do
        [ -f "$p/review-cmd.sh" ] && { (cd "$p" && pwd -P); return; }
    done
}
INFRA="${ORCH_INFRA:-$(sibling_infra)}"
INFRA="${INFRA:-${HOME:-/nonexistent}/.claude/kit/infra/scripts}"
RUNROOT="${ORCH_RUN_ROOT:-${HOME:-/nonexistent}/.claude/orchestrate-runs}"

check_runid() {
    case "$1" in .|..|''|*[!A-Za-z0-9._-]*)
        die "runid may only contain [A-Za-z0-9._-] and may not be . or .., got '$1'" ;;
    esac
}

# load_run <runid> — RUNID BASE_SHA BASE_BRANCH BASE_REPO ORCH_BRANCH ORCH_WT GRAPH MAX PRD SKIP_UNKNOWN
# PRD_SLICES (the PRD's child count; empty without --prd) INFRA_PIN (infra's scripts at launch)
load_run() {
    check_runid "$1"
    RUN_DIR="$RUNROOT/$1"
    [ -f "$RUN_DIR/run.env" ] || die "no launched run '$1' (no $RUN_DIR/run.env)"
    # shellcheck disable=SC1091
    . "$RUN_DIR/run.env"
    # The infra the run launched with, not whatever the shared kit link points at now (a session
    # started mid-run relinks it); exported so modules, reviews and follow-up inherit it.
    if [ -z "${ORCH_INFRA:-}" ] && [ -n "${INFRA_PIN:-}" ]; then INFRA="$INFRA_PIN"; export ORCH_INFRA="$INFRA_PIN"; fi
}

runlog() { CLAUDE_PROJECT_DIR="$BASE_REPO" bash "$WF/run-log.sh" "$@"; }
# run_state <key> — one derived set (in_flight, merged, held) from the run log, space-separated.
# Fails loudly: an empty set read from a log that could not be read admits an issue twice,
# re-admits a merged or held one, or lets end-run.sh stop nothing. Capture it and check, never
# pipe it:  x="$(run_state in_flight)" || exit 1
run_state() {
    local out
    out="$(runlog state "$RUNID")" || die "cannot read the run log"
    sed -n "s/^$1=//p" <<<"$out" | tr ',' ' '
}

# claim_run — tie the run to the Claude Code session driving it: stop-guard.sh holds that session's
# turn open while only that session can move the run on. launch.sh claims it, every --wait re-claims it
# (a restarted session takes over), end-run.sh and `handle-report.sh --detach` drop it.
claim_run() { [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || printf '%s\n' "$CLAUDE_CODE_SESSION_ID" >"$RUN_DIR/owner"; }
# paused_lines — for every paused issue, the actionable line it was paused with (line 2 of its
# `paused` file; line 1 is the state). Re-printed by every --wait and --next until resolved: a call
# that died after pausing must not lose a conflict or a question. Once a merger claimed #N with
# `--merging N` (line 3: `merging <epoch>`), the conflict line gives way to merging_line. Mergers run
# in the foreground, so whoever reads that line has no merger running.
# The worker can write its run dir, so a stored line is printed only when it names its own issue,
# with no control characters and capped at 1000.
paused_lines() {
    local f n l
    for f in "$RUN_DIR"/issue-*/paused; do
        [ -f "$f" ] || continue
        n="${f%/paused}"; n="${n##*/issue-}"
        case "$n" in ''|*[!0-9]*) continue ;; esac   # a forged run dir name: not an issue
        if merging_since "$n" >/dev/null; then merging_line "$n"; else paused_line "$n"; fi
    done
}
# paused_line <N> — #N's stored line, cleaned and capped, only when it names #N; else nothing.
paused_line() {
    local l; l="$(sed -n 2p "$(issue_dir "$1")/paused" 2>/dev/null | tr -d '[:cntrl:]' | cut -c1-1000)"
    case "$l" in "needs-human #$1 "*|"conflict #$1 "*|"queued #$1 "*|"checking #$1 "*|"unchecked #$1 "*) printf '%s\n' "$l" ;; esac
}
# merging_since <N> — when --merging recorded #N's merger (HH:MM), or fails when none is recorded.
merging_since() {
    local t; t="$(sed -n 3p "$(issue_dir "$1")/paused" 2>/dev/null)"
    case "$t" in merging) echo "?" ;; "merging "*[0-9]) date -d "@${t#merging }" +%H:%M 2>/dev/null || echo "?" ;; *) return 1 ;; esac
}
merging_line() { echo "merging #$1 since $(merging_since "$1") — no merger is running if you are reading this: if yours landed, run handle-report.sh $RUNID --merged $1; if it returned a conflict-stop, handle-report.sh $RUNID --hold $1 --merger-stopped; otherwise handle-report.sh $RUNID --merging $1 --again, then spawn workflow:merger"; }
issue_dir() { printf '%s/issue-%s' "$RUN_DIR" "$1"; }
# pause_state <N> — line 1 of #N's `paused` file: needs-human | conflict | post-fold (merged, its
# check failed) | checking (merged, its check running) | unchecked (merged, its check gave no
# verdict) | fold-queued.
pause_state() { head -1 "$(issue_dir "$1")/paused" 2>/dev/null; }
# held_by <states, as an ERE> — the first issue paused in one of them, else nothing.
held_by() { grep -lxE "$1" "$RUN_DIR"/issue-*/paused 2>/dev/null | head -1 | sed 's|.*/issue-\([0-9]*\)/paused|\1|'; }
worktree_of() { printf '%s/.worktrees/%s/issue-%s' "$BASE_REPO" "$RUNID" "$1"; }
tier_of() { jq -r --argjson n "$1" '.issues[] | select(.n == $n) | .tier // empty' "$GRAPH"; }
has_label() { jq -e --argjson n "$1" --arg l "$2" '.issues[] | select(.n == $n) | .labels | index($l)' "$GRAPH" >/dev/null 2>&1; }
# detach <pidfile> <log> <NAME=VALUE> <script> <arg…> — run <script> detached from this Bash call, as
# its own group leader, with NAME=VALUE in its environment. The CHILD writes its own pid (temp +
# rename) before it execs the script: nothing ever runs without its pid recorded, or it could be
# neither waited on nor stopped. The parent checks the pid landed; if not, it stops the group and
# fails. fd 9 closed (see run_lock), and the lock's flags dropped: an entry point run inside it (a
# worker running this repo's tests) would otherwise skip the run lock.
detach() {
    local pidfile="$1" log="$2" var="$3" pid; shift 3
    rm -f "$pidfile" "$pidfile.tmp"
    # shellcheck disable=SC2016  # $$ and $0 expand in the child
    pid="$( set -m; env -u ORCH_LOCKED -u ORCH_DEADLINE "$var" nohup bash -c 'echo "$$" >"$0.tmp" && mv -fT "$0.tmp" "$0" && exec bash "$@"' \
        "$pidfile" "$@" >>"$log" 2>&1 </dev/null 9>&- & echo "$!" )"
    for _ in $(seq 1 50); do [ "$(head -1 "$pidfile" 2>/dev/null)" = "$pid" ] && return 0; sleep 0.1; done
    kill -- -"$pid" 2>/dev/null
    return 1
}
# start_module <N> <tier> | start_module <N> --resume <answer> — detach run-issue.sh; any old status
# removed FIRST, synchronously, so a --wait never reads the previous module's status as this one's.
start_module() {
    local n="$1" d; shift
    d="$(issue_dir "$n")"; mkdir -p "$d" || return 1
    rm -f "$d/status"
    if [ "$1" = --resume ]; then set -- --resume "$d" "$2"; else set -- "$1" "$n" "$(worktree_of "$n")" "$d"; fi
    detach "$d/pid" "$d/run.log" "ORCH_WORKER=$RUNID/$n" "$WF/run-issue.sh" "$@"
}
# start_check <N> — detach #N's post-fold check (post-check.sh): it may outlast any Bash call.
# POSTFOLD_TIMEOUT only stops a check that hangs, so it is far above any call's length. Tagged so
# reap.sh can stop it: `timeout` leads its own group, which a group kill would miss.
start_check() {
    local d; d="$(issue_dir "$1")"
    rm -f "$d/check.rc"
    detach "$d/check.pid" "$d/run.log" "ORCH_WORKER=$RUNID/$1.check" "$WF/post-check.sh" "$d" "$RUNID" "$1" "${POSTFOLD_TIMEOUT:-1800}"
}
# current_tier <N> — the tier of the issue's newest module: the last .to (an `escalated` event, or an
# admission that resumed a higher tier's build) since its last admission, else its label. From the run log, never the run dir — the worker can write that.
# An unparseable (torn) line is skipped, as `state` does; an unreadable log fails (1).
current_tier() {
    local log t
    log="$(runlog replay "$RUNID" 2>/dev/null)" || return 1
    t="$(jq -Rrn --argjson n "$1" '[inputs | fromjson? | select(type == "object" and .n == $n)]
        | .[((map(.event) | rindex("admitted")) // 0):] | map(select(.event == "escalated" or .event == "admitted") | .to // empty) | last // empty' <<<"$log")"
    printf '%s\n' "${t:-$(tier_of "$1")}"
}

# leader_pid <pidfile> <script> <dir> — the recorded pid, printed only while it is still that process:
# it leads its own group AND runs <script> on <dir>. Anything else is long gone and its pid may
# have been handed to an unrelated process: never signalled, never waited on.
leader_pid() {
    local pid
    pid="$(head -1 "$1" 2>/dev/null)"
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')" = "$pid" ] || return 1
    # Exact argv bytes from /proc (ps renders non-ASCII as '?' under a C locale).
    # Captured, never `| grep -q`: under pipefail grep's early exit SIGPIPEs tr on a >64 KiB argv.
    local args; args="$(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null)" || return 1
    grep -q "/${2//./\\.}\$" <<<"$args" && grep -qFx -- "$3" <<<"$args" || return 1
    echo "$pid"
}
module_pid() { local d; d="$(issue_dir "$1")"; leader_pid "$d/pid" run-issue.sh "$d"; }
check_pid() { local d; d="$(issue_dir "$1")"; leader_pid "$d/check.pid" post-check.sh "$d"; }
# exited <N> — the ONE liveness test: never the status file.
exited() { ! module_pid "$1" >/dev/null; }
# group_kill <N> — group-kill the module (it leads its own group), bounded wait. No module_pid:
# already gone (0). handle-report.sh (--hold, --retry) and end-run.sh (every in-flight issue).
group_kill() {
    local pid
    pid="$(module_pid "$1")" || return 0
    kill -- -"$pid" 2>/dev/null
    for _ in $(seq 1 30); do exited "$1" && return 0; sleep 2; done
    exited "$1" || kill -9 -- -"$pid" 2>/dev/null; sleep 1
    exited "$1"
}

# fold_sha <N> [<rev>] — issue-N's newest fold into the run branch, found by STRUCTURE (a merger
# writes its own merge messages): the newest first-parent merge on ORCH_BRANCH since launch whose
# second parent is <rev> (default issue-N) or an ancestor of it, and which <rev> does not itself
# contain (a branch cut from the run branch carries every earlier fold). <rev> lets a caller ask about
# a snapshot (prev/issue-N-<runid>) whose issue-N is gone. Prints the sha; fails when there is none.
fold_sha() {
    local m rev="${2:-refs/heads/issue-$1}"
    git -C "$BASE_REPO" rev-parse -q --verify "$rev^{commit}" >/dev/null 2>&1 || return 1
    for m in $(git -C "$BASE_REPO" rev-list --first-parent --merges "$BASE_SHA..$ORCH_BRANCH" 2>/dev/null); do
        git -C "$BASE_REPO" merge-base --is-ancestor "$m^2" "$rev" 2>/dev/null \
            && ! git -C "$BASE_REPO" merge-base --is-ancestor "$m" "$rev" 2>/dev/null \
            && { echo "$m"; return 0; }
    done
    return 1
}
# fold_reverted <N> [<rev>] — issue-N's fold (fold_sha, same <rev>) was reverted by a later commit, and that revert not
# reverted in turn: issue-N is an ancestor of the branch but its work is not on it, so it has NOT
# landed. The revert is read from the `This reverts commit <sha>` line git revert writes.
fold_reverted() {
    local m
    m="$(fold_sha "$@")" && reverted "$m"
}
# reverted <merge sha> — the same, for a merge already located.
reverted() {
    local r
    r="$(git -C "$BASE_REPO" log -1 --format=%H --grep="This reverts commit $1" "$1..$ORCH_BRANCH" 2>/dev/null)"
    [ -n "$r" ] || return 1
    [ -z "$(git -C "$BASE_REPO" log -1 --format=%H --grep="This reverts commit $r" "$r..$ORCH_BRANCH" 2>/dev/null)" ]
}

# Every fold is bracketed by `check.base`, the run branch's tip before the merge, written before the
# merge is made: everything above it has passed nothing yet, whatever happens to issue-N afterwards.
check_base() {
    local b; b="$(head -1 "$(issue_dir "$1")/check.base" 2>/dev/null)"
    case "$b" in ''|*[!0-9a-f]*) return 1 ;; esac
    git -C "$ORCH_WT" merge-base --is-ancestor "$b" HEAD 2>/dev/null && echo "$b"
}
# check_merge <N> — the first commit above check.base (#N's merge); nothing when none was made. Fails
# when that cannot be told, which is never the same as "none".
check_merge() {
    local base out
    base="$(check_base "$1")" && out="$(git -C "$ORCH_WT" rev-list --first-parent "$base..HEAD")" || return 1
    printf '%s\n' "${out##*$'\n'}"   # no `| head -1`: under pipefail its early exit fails the pipe
}
# stop_check <N> — every process of #N's check, the hook under a dead post-check.sh included.
stop_check() {
    bash "$INFRA/reap.sh" "$RUNID/$1.check" >/dev/null 2>&1
    ! check_pid "$1" >/dev/null || die "could not stop #$1's post-fold check"
}
# snapshot <worktree> <message> — a commit of HEAD plus whatever is uncommitted (HEAD itself when
# nothing is), made through a throwaway index: the worktree and its own index never move.
snapshot() {
    local g=(git -C "$1" -c core.fsmonitor=false -c core.hooksPath=/dev/null) tmp head tree snap
    head="$("${g[@]}" rev-parse HEAD 2>/dev/null)" || return 1
    tmp="$(mktemp -d)" || return 1
    snap="$head"
    if GIT_INDEX_FILE="$tmp/index" "${g[@]}" read-tree HEAD >/dev/null 2>&1 \
        && GIT_INDEX_FILE="$tmp/index" "${g[@]}" add -A >/dev/null 2>&1; then
        tree="$(GIT_INDEX_FILE="$tmp/index" "${g[@]}" write-tree 2>/dev/null)"
        if [ -n "$tree" ] && [ "$tree" != "$("${g[@]}" rev-parse "HEAD^{tree}" 2>/dev/null)" ]; then
            snap="$("${g[@]}" -c user.name=orchestrate -c user.email=orchestrate@localhost \
                commit-tree "$tree" -p "$head" -m "$2" 2>/dev/null 9>&-)" || snap="$head"
        fi
    fi
    rm -rf "${tmp:?}"
    echo "$snap"
}
# set_aside <N> <rev> — the orchestration worktree back at <rev> with nothing lying about. What that
# would lose (commits above <rev>, uncommitted files) goes to a new prev/unchecked-<N>-<runid> branch
# first, and is named. Fails, touching nothing, when it cannot be kept.
set_aside() {
    local n="$1" rev="$2" dirty snap br k=1
    # Said outright: a user's showUntrackedFiles=no would hide files `clean` then deletes. Changes
    # inside a submodule are neither snapshotted nor touched by reset and clean, so they do not count.
    dirty="$(git -C "$ORCH_WT" status --porcelain --untracked-files=normal --ignore-submodules=dirty)" || return 1
    if [ -n "$dirty" ] || [ "$(git -C "$ORCH_WT" rev-parse "$rev")" != "$(git -C "$ORCH_WT" rev-parse HEAD)" ]; then
        snap="$(snapshot "$ORCH_WT" "WIP: set aside from #$n by run $RUNID")" || return 1
        [ -z "$dirty" ] || [ "$snap" != "$(git -C "$ORCH_WT" rev-parse HEAD)" ] \
            || { echo "cannot keep these changes in $ORCH_WT: ${dirty//$'\n'/; }" >&2; return 1; }
        br="prev/unchecked-$n-$RUNID"
        while git -C "$ORCH_WT" show-ref --verify --quiet "refs/heads/$br"; do k=$((k + 1)); br="prev/unchecked-$n-$RUNID-$k"; done
        git -C "$ORCH_WT" branch "$br" "$snap" >/dev/null 2>&1 || return 1
        echo "set aside from #$n: kept on $br"
    fi
    git -C "$ORCH_WT" reset -q --hard --no-recurse-submodules "$rev" && git -C "$ORCH_WT" clean -fdq
}
# drop_check <N> — #N is being given up while its merge has not passed (held, or the run ends): stop
# the check and take the merge, and whatever was committed on it, off the run branch. A merge a
# merger already reverted is left as it is. Work logged as merged never leaves the branch: fold()
# sets check.base below a merge it finds already there, so another issue may have landed since, and
# then only a person can take #N's out (a revert, which this then accepts).
drop_check() {
    case "$(pause_state "$1")" in checking|unchecked|post-fold|conflict) ;; *) return 0 ;; esac
    stop_check "$1"
    local base
    base="$(check_base "$1")" || die "cannot tell where #$1's merge starts ($(issue_dir "$1")/check.base) — take it off $ORCH_BRANCH by hand, then write the branch's tip into that file"
    ! git -C "$ORCH_WT" diff --quiet "$base" HEAD || return 0
    local log k sha m
    log="$(runlog replay "$RUNID")" || die "cannot read the run log — #$1's merge is left where it is"
    while read -r k sha; do
        git -C "$ORCH_WT" merge-base --is-ancestor "$sha" HEAD 2>/dev/null \
            && ! git -C "$ORCH_WT" merge-base --is-ancestor "$sha" "$base" || continue
        # The newest merge of #N still standing, else the first one above check.base.
        m="$(fold_sha "$1")" && ! reverted "$m" || m="$(check_merge "$1")" || die "cannot locate #$1's merge — nothing changed"
        if reverted "$m"; then
            echo "#$1's merge is reverted; anything else of #$1's above ${base:0:7} stays — check: git -C $ORCH_WT log --first-parent --oneline $base..HEAD"
            return 0
        fi
        die "#$k landed above #$1's merge, so taking #$1's off would take #$k's with it — nothing changed. Revert it instead (git -C $ORCH_WT revert -m 1 $m), then run this again (undone some other way: write the branch's tip into $(issue_dir "$1")/check.base)"
    done < <(jq -Rr 'fromjson? | select(type == "object" and .event == "merged") | "\(.n) \(.sha)"' <<<"$log")
    set_aside "$1" "$base" || die "could not take #$1's unchecked merge off $ORCH_BRANCH"
}

# safe_git <worktree> <git args…> — host git inside a WORKER's worktree. The worker can write that
# worktree's git admin dir (commondir, config), so first re-run the containment check
# (common-git-dir.sh --roots), and switch off the config-driven code paths (fsmonitor,
# hooks) as salvage() does. Fails (1) when the check refuses: the caller leaves that worktree alone.
# fd 9 closed: callers hold the run lock (see run_lock).
safe_git() {
    local wt="$1"; shift
    bash "$INFRA/common-git-dir.sh" --roots "$wt" >/dev/null 2>&1 || return 1
    git -C "$wt" -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@" 9>&-
}

# repo_hook <name> <dest> — copy the repo's .orchestrate/<name>.sh, as of the LAUNCH commit, to
# <dest>; fails when it has none. Never read from a worktree: workers write those, and the hook
# runs on the host. Hooks: `provision.sh` (admit.sh, before an issue's module starts),
# `teardown.sh` (end-run.sh) and `post-fold.sh` (post-check.sh, detached after each clean fold;
# non-zero hands the issue to the merger), all called with <runid> <issue> <worktree>.
repo_hook() { git -C "$BASE_REPO" show "$BASE_SHA:.orchestrate/$1.sh" >"$2" 2>/dev/null; }

# hook_timeout <seconds> — the timeout of a hook that runs inside a call, held to half a call's budget
# (285 s), so a fresh call always fits it with its kill grace and margin (hook_fits: 285 + 30 + 20 <
# 570): "not enough budget left" means "wait for the next call", never "never". --wait stops waiting
# while 360 s are left (≤ 210 s of waiting on a full budget), so a provision hook still fits after it.
# The post-fold check runs detached (start_check) and is bound by neither.
hook_timeout() {
    local cap=$(( ${ORCH_BUDGET:-570} / 2 ))
    if [ "$1" -le "$cap" ]; then echo "$1"; else echo "$cap"; fi
}

# hook_run <seconds> <cmd…> — a repo hook under `timeout`, KILLed HOOK_KILL_AFTER (30) s after the
# TERM: a hook that traps TERM must not run on forever inside the run lock.
hook_run() { timeout -k "${HOOK_KILL_AFTER:-30}" "$@"; }
# hook_fits <seconds> — a hook of that timeout, its kill grace and a 20 s margin all fit in what is
# left of this call's budget. The budget is everything: the 30 s between ORCH_BUDGET (570) and Bash's
# 600 s cap is already spent on the lock wait (≤ 20 s, ORCH_LOCK_WAIT) before the budget starts.
hook_fits() { [ $(( $(budget_left) - 20 - ${HOOK_KILL_AFTER:-30} )) -ge "$1" ]; }

# run_lock — one admit/handle-report at a time per run. A Bash call that outlives its
# timeout keeps running in the background; without the lock the next call would admit the
# same issues again. handle-report.sh holds it and exports ORCH_LOCKED, so the admit.sh it
# calls does not wait on its own parent.
#
# The lock is fd 9. EVERY background process these scripts start — a module (start_module),
# a hook's daemon — must get `9>&-`: a flock belongs to the open file, so a child that
# inherited fd 9 would hold the run's lock for its whole life.
#
# The call's wall-clock BUDGET (ORCH_DEADLINE) starts once the lock is held: a call that
# waited on the lock must not inherit a budget it spent waiting. The wait is short — the
# loser just says `waiting:` and is called again.
# run_lock [strict] — `strict` is for a call carrying the human's input (an answer, a
# resource, a merger's landing): losing the race must be an error to retry, never a
# `waiting:` line the runbook ignores, which would drop that input.
run_lock() {
    [ -z "${ORCH_LOCKED:-}" ] || return 0
    exec 9>"$RUN_DIR/.lock" || die "cannot open $RUN_DIR/.lock"
    if ! flock -w "${ORCH_LOCK_WAIT:-20}" 9; then
        [ "${1:-}" != strict ] || die "run $RUNID is busy (another admit.sh or handle-report.sh) — retry this command"
        echo "waiting: another admit.sh or handle-report.sh is still running on run $RUNID"
        exit 0
    fi
    export ORCH_LOCKED=1
    ORCH_DEADLINE=$(( $(date +%s) + ${ORCH_BUDGET:-570} ))
    export ORCH_DEADLINE
}
budget_left() { echo $(( ${ORCH_DEADLINE:-0} - $(date +%s) )); }