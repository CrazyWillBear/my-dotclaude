#!/usr/bin/env bash
#
# Tests for the detached post-fold check: handle-report.sh starting it (post-check.sh), picking its
# verdict up, and what waits on it meanwhile (folds, admission, the stop hook).
#
# The REAL scripts and the REAL infra run against a real git repo. The repo's post-fold.sh obeys
# files in $CTL/<runid>/: `hold` (stay running while it exists), `fail` (then fail).
#
# Run: bash plugins/workflow/tests/test_post-fold.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
REAP="$(cd "$SCRIPT_DIR/../../infra/scripts" && pwd)/reap.sh"
WORK="$(mktemp -d)"
export CTL="$WORK/ctl"
cleanup() {
    local d
    for d in "$CTL"/*/; do rm -f "$d/hold"; bash "$REAP" "$(basename "$d")/" >/dev/null 2>&1; done
    rm -rf "${WORK:?}"
}
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3' in '$2')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs" HANDLE_WAIT_TIMEOUT=1 HANDLE_WAIT_INTERVAL=1
unset CLAUDE_PROJECT_DIR ORCH_LOCKED ORCH_DEADLINE ORCH_INFRA POSTFOLD_TIMEOUT
REPO="$WORK/repo"
git init -q -b dev "$REPO"
git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
mkdir "$REPO/.orchestrate"
cat >"$REPO/.orchestrate/post-fold.sh" <<'HOOK'
c="$CTL/$1"
echo "$2" >>"$c/ran"
echo "......"
[ ! -e "$c/litter" ] || : >litter
[ ! -e "$c/killed" ] || kill -TERM $$
while [ -e "$c/hold" ]; do sleep 0.2; done
[ -e "$c/fail" ] || exit 0
printf '%s\n' "tests/test_x.py ....F..      [100%]" "FAILED tests/test_x.py::test_y - boom" "1 failed, 6 passed in 352s" "..."
exit 1
HOOK
printf 'x\n' >"$REPO/f"; git -C "$REPO" add -A; git -C "$REPO" commit -qm init

R=""   # the current run; each scenario gets its own
rdir() { printf '%s/%s/issue-%s' "$ORCH_RUN_ROOT" "$R" "$1"; }
orch() { printf '%s/orch-%s' "$WORK" "$R"; }
rl() { (cd "$REPO" && bash "$WF/run-log.sh" "$@"); }
# done_issue <N> — #N built on its own branch and admitted, its module gone and `done`
done_issue() {
    git -C "$REPO" worktree add -q -b "issue-$1" "$REPO/.worktrees/$R/issue-$1" "orchestrate-$R"
    printf '%s\n' "$1" >"$REPO/.worktrees/$R/issue-$1/$R-$1"
    git -C "$REPO/.worktrees/$R/issue-$1" add -A; git -C "$REPO/.worktrees/$R/issue-$1" commit -qm "issue $1"
    mkdir -p "$(rdir "$1")"; echo done >"$(rdir "$1")/status"
    rl append "$R" admitted "{\"n\":$1}"
}
# newrun <runid> [N…] — a launched run with those issues done; issue branches are per run
newrun() {
    R="$1"; shift
    local n graph="$WORK/graph-$R.json"
    git -C "$REPO" for-each-ref --format='%(refname:short)' 'refs/heads/issue-*' | while read -r n; do git -C "$REPO" branch -q -m "$n" "old-$R-$n" 2>/dev/null; done
    git -C "$REPO" worktree add -q -b "orchestrate-$R" "$(orch)" dev
    mkdir -p "$CTL/$R" "$ORCH_RUN_ROOT/$R"
    for n in "$@"; do printf '{"n":%s,"title":"t","state":"open","labels":[],"tier":"trivial","body":"","comments":"","blockedBy":[]}\n' "$n"; done \
        | jq -s '{issues: ., blockerStates: {}, mockDebtOpen: []}' >"$graph"
    printf 'RUNID=%s\nBASE_SHA=%s\nBASE_BRANCH=dev\nBASE_REPO=%s\nORCH_BRANCH=orchestrate-%s\nORCH_WT=%s\nGRAPH=%s\nMAX=1\nPRD=\nSKIP_UNKNOWN=\n' \
        "$R" "$(git -C "$REPO" rev-parse dev)" "$REPO" "$R" "$(orch)" "$graph" >"$ORCH_RUN_ROOT/$R/run.env"
    for n in "$@"; do done_issue "$n"; done
}
run() { OUT="$(cd "$(orch)" && CLAUDE_CODE_SESSION_ID="$R" bash "$WF/handle-report.sh" "$R" "$@" 2>&1)"; RC=$?; }
# short — a call with almost no budget left: a check still running is left to run
short() { ORCH_BUDGET=31 run "$@"; }
merged() { rl state "$R" | sed -n 's/^merged=//p'; }
state_of() { head -1 "$(rdir "$1")/paused" 2>/dev/null; }
landed() { git -C "$(orch)" merge-base --is-ancestor "issue-$1" HEAD && echo yes || echo no; }
# ended <N> — wait for #N's check to leave its verdict
ended() { for _ in $(seq 1 100); do [ -s "$(rdir "$1")/check.rc" ] && return 0; sleep 0.1; done; no "#$1's check never ended"; }
# kill_check <N> — the check dies partway: no verdict, no process
kill_check() {
    for _ in $(seq 1 100); do [ -s "$CTL/$R/ran" ] && break; sleep 0.1; done
    bash "$REAP" "$R/$1.check" >/dev/null
}
# stop — what the stop hook says to the run's session
stop() { jq -cn --arg s "$R" '{session_id: $s, background_tasks: []}' | bash "$WF/stop-guard.sh" 2>&1 | jq -r '.reason // empty'; }

echo "test: a quick check is settled in the same call"
newrun q 1
run --wait
assert_contains "merged at once" "$OUT" "merged #1"
assert_equals "logged" "$(merged)" "1"
assert_equals "no pause left" "$(state_of 1)" ""
assert_not_contains "never reported as checking" "$OUT" "checking #1"

echo "test: a slow check that passes"
newrun sp 1 2
: >"$CTL/sp/hold"
short --wait
assert_contains "left running" "$OUT" "checking #1 its post-fold check is running"
assert_equals "not merged yet" "$(merged)" ""
assert_contains "no new work meanwhile" "$OUT" "no new work while #1's post-fold check has not passed"
short --wait
assert_contains "#2's fold queues behind it" "$OUT" "queued #2"
short --wait
assert_contains "--wait waits on the check like a module" "$OUT" "waiting: 1"
assert_equals "nothing else landed on the unchecked tree" "$(landed 2)" "no"
assert_contains "the stop hook holds the turn for it" "$(stop)" "#1"
short --merged 1
assert_contains "--merged cannot pass it" "$OUT" "has not passed"
rm "$CTL/sp/hold"; ended 1
run --wait
assert_contains "the verdict is picked up" "$OUT" "merged #1"
assert_contains "and the queued fold lands" "$OUT" "merged #2"
assert_equals "both logged" "$(merged)" "1,2"

echo "test: a slow check that fails"
newrun sf 1
: >"$CTL/sf/hold"; : >"$CTL/sf/fail"
short --wait
rm "$CTL/sf/hold"; ended 1
run --wait
assert_contains "handed to the merger" "$OUT" "conflict #1 post-fold"
assert_contains "naming what failed" "$OUT" "FAILED tests/test_x.py::test_y - boom|1 failed, 6 passed in 352s"
assert_not_contains "without the progress dots" "$OUT" "..."
assert_equals "not merged" "$(merged)" ""
assert_equals "parked for the merger" "$(state_of 1)" "post-fold"

echo "test: a check that dies partway is started again"
newrun d 1
: >"$CTL/d/hold"
short --wait
kill_check 1; : >"$CTL/d/ran"
short --wait
assert_not_contains "without a stray shell error" "$OUT" "No such file"
assert_contains "says so" "$OUT" "checking #1 its post-fold check died without a result; starting it again"
assert_equals "not merged on no verdict" "$(merged)" ""
rm "$CTL/d/hold"; ended 1
run --wait
assert_contains "and the second run's verdict counts" "$OUT" "merged #1"

echo "test: a check that dies twice goes to a human, not round again"
newrun dd 1
: >"$CTL/dd/hold"
short --wait
kill_check 1; : >"$CTL/dd/ran"
short --wait
kill_check 1
short --wait
assert_contains "no verdict" "$OUT" "unchecked #1 its post-fold check died twice without a result"
assert_equals "not merged" "$(merged)" ""

echo "test: a timeout is not a failure and not a pass"
newrun to 1 2
: >"$CTL/to/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1
run --wait
assert_contains "says it timed out, and after how long" "$OUT" "unchecked #1 its post-fold check timed out after 1 s"
assert_not_contains "no merger" "$OUT" "workflow:merger"
assert_equals "not merged" "$(merged)" ""
run --wait   # #2's fold queues behind it, if the first of these calls has not queued it already
run --wait   # nothing left to wait on
assert_equals "nothing else lands" "$(landed 2)" "no"
assert_contains "the line is repeated" "$OUT" "unchecked #1"
assert_contains "and waits on a person" "$OUT" "paused: #1 (unchecked)"
assert_equals "so the turn may end, queued fold and all" "$(stop)" ""
run --merged 1
assert_contains "--merged cannot pass it" "$OUT" "has not passed"
rm "$CTL/to/hold"
run --recheck 1
assert_contains "--recheck runs it again and takes its verdict" "$OUT" "merged #1"
assert_contains "and lands what waited" "$OUT" "merged #2"

echo "test: --hold on a running check stops it and takes its merge off the run branch"
newrun h 1 2
: >"$CTL/h/hold"
short --wait
short --wait   # #2's fold queues behind the check
for _ in $(seq 1 100); do [ -s "$CTL/h/ran" ] && break; sleep 0.1; done
short --hold 1
assert_contains "held" "$OUT" "held #1"
assert_equals "no process of the check is left" "$(bash "$REAP" --list h/1.check)" ""
assert_equals "its unchecked merge is gone" "$(landed 1)" "no"
assert_equals "its branch keeps the work" "$(git -C "$REPO" show issue-1:h-1)" "1"
assert_equals "the queued fold then lands on the clean tree and is checked" "$(landed 2)" "yes"
rm "$CTL/h/hold"

# commit_on <N> — a new commit on issue-N after its fold, as a person fixing something would
commit_on() { git -C "$REPO/.worktrees/$R/issue-$1" commit -q --allow-empty -m later; }
started() { for _ in $(seq 1 100); do [ -s "$CTL/$R/ran" ] && return 0; sleep 0.1; done; no "the hook never ran"; }
tip() { git -C "$(orch)" rev-parse HEAD; }
dev() { git -C "$REPO" rev-parse dev; }

echo "test: a commit on the issue branch after its fold does not release its unchecked merge"
newrun c 1
: >"$CTL/c/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
commit_on 1
: >"$CTL/c/fail"; rm "$CTL/c/hold"
run --recheck 1
assert_contains "the verdict is still about that merge" "$OUT" "conflict #1 post-fold"
assert_not_contains "never held with the merge left on the branch" "$OUT" "held #1"
run --hold 1
assert_equals "--hold takes the failed merge off" "$(tip)" "$(dev)"
assert_equals "and keeps it on a branch" "$(git -C "$REPO" show prev/unchecked-1-c:c-1)" "1"
assert_contains "which it names" "$OUT" "kept on prev/unchecked-1-c"

echo "test: a failed merge a merger already reverted is left as history"
newrun rv 1
: >"$CTL/rv/fail"
run --wait
git -C "$(orch)" revert -m 1 --no-edit HEAD >/dev/null; REVERTED="$(tip)"
run --hold 1
assert_contains "held" "$OUT" "held #1"
assert_equals "nothing rewritten" "$(tip)" "$REVERTED"

echo "test: a pause left behind by a call that died after logging merged is lifted"
newrun st 1 2
rl append st merged '{"n":1,"sha":"x"}'
echo checking >"$(rdir 1)/paused"
run --wait
assert_equals "lifted" "$(state_of 1)" ""
assert_contains "and the next fold is not queued behind it" "$OUT" "merged #2"

echo "test: a call that died before it merged folds again"
newrun bm 1
git -C "$(orch)" rev-parse HEAD >"$(rdir 1)/check.base"; echo checking >"$(rdir 1)/paused"
run --wait
assert_equals "not recorded merged on nothing" "$(merged)" ""
run --wait
assert_contains "folded and checked" "$OUT" "merged #1"
assert_equals "the check ran" "$(cat "$CTL/bm/ran")" "1"

echo "test: a restart first stops what the dead check left running"
newrun sv 1
: >"$CTL/sv/hold"; : >"$CTL/sv/litter"
short --wait
started
OLD="$(bash "$REAP" --list sv/1.check | sort)"
kill -9 "$(cat "$(rdir 1)/check.pid")"
rm "$CTL/sv/litter"
short --wait
assert_contains "restarted" "$OUT" "starting it again"
assert_equals "none of the old processes is left" "$(comm -12 <(printf '%s\n' "$OLD") <(bash "$REAP" --list sv/1.check | sort))" ""
assert_equals "nor what it left in the tree" "$(ls "$(orch)/litter" 2>/dev/null)" ""
rm "$CTL/sv/hold"

echo "test: a check killed before its limit gave no verdict"
newrun k 1
: >"$CTL/k/killed"
run --wait
assert_contains "unchecked, not failed" "$OUT" "unchecked #1 its post-fold check was killed after"
assert_not_contains "no merger" "$OUT" "workflow:merger"

echo "test: a timeout that is not a whole number stops the call before anything changes"
newrun bad 1
POSTFOLD_TIMEOUT=45m run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$OUT" "POSTFOLD_TIMEOUT must be a whole number of seconds"
assert_equals "nothing merged" "$(tip)" "$(dev)"

echo "test: a merge that cannot be located is never read as none"
newrun nl 1
: >"$CTL/nl/hold"
short --wait
started
echo 0000000000000000000000000000000000000000 >"$(rdir 1)/check.base"
rm "$CTL/nl/hold"; ended 1
run --wait
assert_contains "no verdict" "$OUT" "unchecked #1 its post-fold check cannot be tied to its merge"
assert_equals "not recorded merged" "$(merged)" ""
run --hold 1
assert_equals "--hold fails closed" "$RC" "1"
assert_contains "and says what to do" "$OUT" "take it off orchestrate-nl by hand"
git -C "$(orch)" reset -q --hard dev; tip >"$(rdir 1)/check.base"
run --hold 1
assert_contains "which then works" "$OUT" "held #1"

echo "test: a fold found already on the branch is checked, not taken on trust"
newrun af 1
: >"$CTL/af/fail"
git -C "$(orch)" merge -q --no-ff --no-edit issue-1
run --wait
assert_contains "checked, and it fails" "$OUT" "conflict #1 post-fold"
assert_equals "not recorded merged" "$(merged)" ""

echo "test: uncommitted work in the orchestration worktree is kept, not wiped"
newrun w 1
: >"$CTL/w/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
printf 'a fix\n' >"$(orch)/f"; printf 'new\n' >"$(orch)/added"
rm "$CTL/w/hold"
run --recheck 1
assert_contains "named" "$OUT" "set aside from #1: kept on prev/unchecked-1-w"
assert_equals "the edit is there" "$(git -C "$REPO" show prev/unchecked-1-w:f)" "a fix"
assert_equals "and the new file" "$(git -C "$REPO" show prev/unchecked-1-w:added)" "new"
assert_contains "and the check still settles" "$OUT" "merged #1"

echo "test: a setting that hides untracked files does not hide them from the snapshot"
newrun uf 1
: >"$CTL/uf/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
printf 'new\n' >"$(orch)/added"
git -C "$REPO" config status.showUntrackedFiles no
rm "$CTL/uf/hold"
run --recheck 1
git -C "$REPO" config --unset status.showUntrackedFiles
assert_equals "the only-untracked file is kept" "$(git -C "$REPO" show prev/unchecked-1-uf:added 2>&1)" "new"

echo "test: a dirty submodule does not leave the run without a way on"
newrun sm 1
: >"$CTL/sm/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
git init -q "$WORK/sublib"; echo lib >"$WORK/sublib/lib.txt"; git -C "$WORK/sublib" add lib.txt
git -C "$WORK/sublib" -c user.email=t@t.t -c user.name=t commit -qm lib
git -C "$(orch)" -c protocol.file.allow=always submodule --quiet add "$WORK/sublib" sub
git -C "$(orch)" commit -qm submodule
: >"$(orch)/sub/leftover"; echo edited >"$(orch)/sub/lib.txt"
git -C "$REPO" config submodule.recurse true   # reset must not reach into it even so
rm "$CTL/sm/hold"
run --recheck 1
git -C "$REPO" config --unset submodule.recurse
assert_equals "nor an edit inside it" "$(cat "$(orch)/sub/lib.txt")" "edited"
assert_contains "settles" "$OUT" "merged #1"
assert_equals "the submodule's own files are left alone" "$(ls "$(orch)/sub/leftover")" "$(orch)/sub/leftover"

echo "test: a reverted merge is never recorded merged"
newrun rr 1
: >"$CTL/rr/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
git -C "$(orch)" revert -m 1 --no-edit HEAD >/dev/null
git -C "$REPO/.worktrees/rr/issue-1" commit -q --amend --allow-empty -m rewritten
rm "$CTL/rr/hold"
run --recheck 1
assert_contains "a passing check on a reverted merge does not count" "$OUT" "does not count: its merge was reverted"
assert_equals "not recorded merged" "$(merged)" ""
newrun rm 1
: >"$CTL/rm/fail"
run --wait
git -C "$(orch)" revert -m 1 --no-edit HEAD >/dev/null
git -C "$REPO/.worktrees/rm/issue-1" commit -q --amend --allow-empty -m rewritten
run --merged 1
assert_contains "--merged refuses it" "$OUT" "was reverted"
assert_equals "not recorded merged either" "$(merged)" ""

echo "test: a merger's unchecked merge is taken off too"
newrun mg 1
git -C "$(orch)" rev-parse HEAD >"$(rdir 1)/check.base"; echo conflict >"$(rdir 1)/paused"
git -C "$(orch)" merge -q --no-ff --no-edit issue-1
git -C "$REPO" branch prev/unchecked-1-mg dev   # an earlier one, from before a retry
run --hold 1
assert_equals "gone from the run branch" "$(tip)" "$(dev)"
assert_contains "without overwriting an earlier keep" "$OUT" "kept on prev/unchecked-1-mg-2"

echo "test: --merged takes a fixed post-fold merge even when the issue branch has moved on"
newrun pm 1
: >"$CTL/pm/fail"
run --wait
commit_on 1
git -C "$(orch)" commit -q --allow-empty -m fix
run --merged 1
assert_contains "recorded" "$OUT" "merged #1"

echo "test: giving one issue up never takes another's logged-merged work off the branch"
newrun z 5 6
git -C "$(orch)" merge -q --no-ff --no-edit issue-6   # a fold whose call lost its pause
M6="$(tip)"
run --wait
assert_contains "#5 lands above it" "$OUT" "merged #5"
: >"$CTL/z/fail"
run --wait
assert_contains "#6 is found on the branch and checked" "$OUT" "conflict #6 post-fold"
BEFORE="$(tip)"
run --hold 6
assert_equals "--hold refuses" "$RC" "1"
assert_contains "naming the landed issue" "$OUT" "#5 landed above #6's merge"
assert_contains "and the way on" "$OUT" "revert -m 1 $M6"
assert_equals "nothing changed" "$(tip)" "$BEFORE"
assert_equals "#5 is still on the branch" "$(landed 5)" "yes"
assert_equals "#6 still parked" "$(state_of 6)" "post-fold"
git -C "$(orch)" revert -m 1 --no-edit "$M6" >/dev/null
run --hold 6
assert_contains "once reverted, held" "$OUT" "held #6"
assert_contains "saying anything else of #6's stays" "$OUT" "#6's merge is reverted; anything else of #6's"
assert_equals "#5 keeps its work" "$(cat "$(orch)/z-5" 2>/dev/null)" "5"
assert_equals "#6's is gone" "$(ls "$(orch)/z-6" 2>/dev/null)" ""

echo "test: a second unreverted merge of the given-up issue is asked for too"
newrun zz 7 8
git -C "$(orch)" merge -q --no-ff --no-edit issue-8; M1="$(tip)"
run --wait
printf 'more\n' >"$REPO/.worktrees/zz/issue-8/zz-more"; git -C "$REPO/.worktrees/zz/issue-8" add -A; git -C "$REPO/.worktrees/zz/issue-8" commit -qm more
: >"$CTL/zz/fail"
run --wait
M2="$(tip)"
run --hold 8
assert_contains "the newest first" "$OUT" "revert -m 1 $M2"
git -C "$(orch)" revert -m 1 --no-edit "$M2" >/dev/null
run --hold 8
assert_contains "then the older" "$OUT" "revert -m 1 $M1"
git -C "$(orch)" revert -m 1 --no-edit "$M1" >/dev/null
run --hold 8
assert_contains "then held" "$OUT" "held #8"

echo "test: a fix committed on a checked tree counts as part of what passed"
newrun fx 1
: >"$CTL/fx/hold"
POSTFOLD_TIMEOUT=1 short --wait
ended 1; run --wait
printf 'fix\n' >"$(orch)/fix"; git -C "$(orch)" add fix; git -C "$(orch)" commit -qm fix
rm "$CTL/fx/hold"
run --recheck 1
assert_equals "the checked tip is what gets logged" "$(rl replay fx | jq -r 'select(.event=="merged") | .sha')" "$(tip)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
