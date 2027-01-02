#!/usr/bin/env bash
#
# Tests for scripts/end-run.sh — integration review, preview, push, one PR with a
# `Closes #N` per merged slice, cleanup. The REAL end-run.sh runs beside the real run-env.sh,
# run-log.sh and merge-fold.sh; follow-up.sh, gh and infra's reap.sh are stubs, and the
# push goes to a real bare remote.
#
# Run: bash plugins/workflow/tests/test_end-run.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_WF="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
WORK="$(mktemp -d)"
cleanup() { for p in ${LEADER:-} ${STRANGER:-}; do kill -- -"$p" 2>/dev/null; done; rm -rf "${WORK:?}"; }
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs" STUB_LOG="$WORK/log" CLAUDE_BOX_ROOT="$WORK/boxes"
unset CLAUDE_PROJECT_DIR
WF="$WORK/wf"; mkdir -p "$WF"
for f in end-run.sh run-env.sh post-check.sh run-log.sh merge-fold.sh with-env.sh; do cp "$REAL_WF/$f" "$WF/"; done
# run-log.sh behind a switch: STUB_RUNLOG_FAIL=<command> makes that call fail.
mv "$WF/run-log.sh" "$WF/run-log-real.sh"
cat >"$WF/run-log.sh" <<'STUB'
#!/usr/bin/env bash
[ "$1" != "${STUB_RUNLOG_FAIL:-}" ] || { echo "run-log.sh: boom" >&2; exit 1; }
exec bash "$(dirname "$0")/run-log-real.sh" "$@"
STUB
cat >"$WF/follow-up.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG.followup"
echo review >>"$STUB_LOG.order"
echo "integration: 0 high, 0 medium, 1 low — nothing filed"
STUB
INFRA="$WORK/infra"; mkdir -p "$INFRA"; export ORCH_INFRA="$INFRA"
cp "$SCRIPT_DIR/../../infra/scripts/common-git-dir.sh" "$SCRIPT_DIR/../../infra/scripts/env-pairs.sh" "$INFRA/"   # the containment tripwire safe_git runs
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$STUB_LOG.reap"\necho "reaped 2 process(es)"\n' >"$INFRA/reap.sh"
BIN="$WORK/bin"; mkdir -p "$BIN"
cat >"$BIN/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = repo ]; then echo "${STUB_DEFAULT:-dev}"; exit 0; fi
if [ "$1 $2" = "pr view" ]; then [ -n "${STUB_PR_VIEW:-}" ] || exit 1; echo "$STUB_PR_VIEW"; exit 0; fi
printf '%s\n' "$@" >"$STUB_LOG.gh"
[ -z "${STUB_OWNER:-}" ] || cat "$STUB_OWNER" >"$STUB_LOG.owner" 2>/dev/null
[ -z "${STUB_PR_FAIL:-}" ] || { echo "boom" >&2; exit 1; }
while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "$STUB_LOG.body"; shift; done
echo "https://github.com/o/r/pull/7"
STUB
chmod +x "$BIN/gh"; export PATH="$BIN:$PATH"

UPSTREAM="$WORK/up.git"; git init -q --bare "$UPSTREAM"
REPO="$WORK/repo"; git init -q -b dev "$REPO"
git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
printf 'x\n' >"$REPO/f"; git -C "$REPO" add f; git -C "$REPO" commit -qm init
git -C "$REPO" remote add origin "$UPSTREAM"; git -C "$REPO" push -q -u origin dev
BASE_SHA="$(git -C "$REPO" rev-parse HEAD)"
ORCH_WT="$WORK/orchwt"; git -C "$REPO" worktree add -q -b orchestrate-r1 "$ORCH_WT" dev
git -C "$ORCH_WT" config user.email t@t.t; git -C "$ORCH_WT" config user.name t
printf 'a\n' >"$ORCH_WT/a"; git -C "$ORCH_WT" add a; git -C "$ORCH_WT" commit -qm "merge issue-11"

# Worker leftovers: #11 merged into the run branch (worktree + issue + prev branch), #13 holds unmerged work.
git -C "$REPO" branch issue-11 orchestrate-r1; git -C "$REPO" branch prev/issue-11-r1 orchestrate-r1
git -C "$REPO" worktree add -q "$REPO/.worktrees/r1/issue-11" issue-11
git -C "$REPO" worktree add -q -b issue-13 "$REPO/.worktrees/r1/issue-13" dev
git -C "$REPO/.worktrees/r1/issue-13" -c user.email=t@t.t -c user.name=t commit -q --allow-empty -m unmerged
git -C "$REPO" branch prev/issue-13-r1 issue-13
# #16 was folded into the run branch and then reverted (a merger's conflict-stop): an ancestor, not landed.
git -C "$REPO" worktree add -q -b issue-16 "$REPO/.worktrees/r1/issue-16" orchestrate-r1
printf "16\n" >"$REPO/.worktrees/r1/issue-16/f16"; git -C "$REPO/.worktrees/r1/issue-16" add f16
git -C "$REPO/.worktrees/r1/issue-16" -c user.email=t@t.t -c user.name=t commit -q -m sixteen
git -C "$ORCH_WT" merge -q --no-ff --no-edit issue-16; git -C "$ORCH_WT" revert -m 1 --no-edit HEAD >/dev/null
# #18 likewise folded and reverted, but its issue-18 branch is gone: only prev/issue-18-r1 holds the work.
git -C "$REPO" branch issue-18 orchestrate-r1; git -C "$REPO" worktree add -q "$WORK/wt18" issue-18
printf "18\n" >"$WORK/wt18/f18"; git -C "$WORK/wt18" add f18; git -C "$WORK/wt18" -c user.email=t@t.t -c user.name=t commit -q -m eighteen
git -C "$REPO" worktree remove "$WORK/wt18"; git -C "$REPO" branch prev/issue-18-r1 issue-18
git -C "$ORCH_WT" merge -q --no-ff --no-edit issue-18; git -C "$ORCH_WT" revert -m 1 --no-edit HEAD >/dev/null
git -C "$REPO" branch -D issue-18 >/dev/null
git -C "$REPO" branch issue-14 orchestrate-r1
git -C "$REPO" worktree add -q "$REPO/.worktrees/r1/issue-14" issue-14
mkdir -p "$WORK/planted"; printf '%s\n' "$WORK/planted" >"$REPO/.git/worktrees/issue-14/commondir"   # a worker rewrote commondir

GRAPH="$WORK/graph.json"
printf '%s' '{"issues":[{"n":11,"title":"one","tier":"standard","labels":[]},{"n":12,"title":"two","tier":"trivial","labels":[]},{"n":13,"title":"three","tier":"complex","labels":[]},{"n":14,"title":"four","tier":"standard","labels":[]},{"n":15,"title":"five","tier":"standard","labels":[],"blockedBy":[99,14]},{"n":17,"title":"seven","tier":"standard","labels":[],"blockedBy":[99,98]},{"n":18,"title":"eight","tier":"standard","labels":[]}],"blockerStates":{"99":"closed-after-launch","14":"open","98":"open"},"mockDebtOpen":[]}' >"$GRAPH"
mkrunenv() {
    mkdir -p "$ORCH_RUN_ROOT/$1"
    cat >"$ORCH_RUN_ROOT/$1/run.env" <<EOF2
RUNID=$1
BASE_SHA=$BASE_SHA
BASE_BRANCH=dev
BASE_REPO=$REPO
ORCH_BRANCH=orchestrate-$1
ORCH_WT=$2
GRAPH=$GRAPH
MAX=8
PRD=20
SKIP_UNKNOWN=
EOF2
}
mkrunenv r1 "$ORCH_WT"
rl() { (cd "$REPO" && bash "$WF/run-log.sh" "$@") >/dev/null; }
for n in 11 12 13; do rl append r1 admitted "{\"n\":$n,\"tier\":\"x\"}"; done
rl append r1 merged '{"n":11,"sha":"aaaaaaa1"}'; rl append r1 merged '{"n":12,"sha":"bbbbbbb2"}'
rl append r1 escalated '{"n":12,"from":"trivial","to":"standard","reason":"review-cap"}'
rl append r1 escalated '{"n":11,"from":"trivial","to":"standard","reason":"a|b"}'   # worker-written: a | must not split the row
rl append r1 held '{"n":13,"why":"drained: failed | x"}'
# #14 was held and then released (--retry), and never re-admitted: its old hold must not show
rl append r1 held '{"n":14,"why":"stale branch"}'; rl append r1 released '{"n":14}'

# run dirs: per-role stream files carrying session ids, a provisioned env file; box transcripts for them and another
for n in 11 12; do mkdir -p "$ORCH_RUN_ROOT/r1/issue-$n"; done
printf '{"type":"system","subtype":"init","session_id":"sid-aaa"}\n' >"$ORCH_RUN_ROOT/r1/issue-11/implementer.jsonl"
printf '{"type":"system","subtype":"init","session_id":"sid-bbb"}\n' >"$ORCH_RUN_ROOT/r1/issue-12/reviewer.jsonl"
printf 'DATABASE_URL=x\0' >"$ORCH_RUN_ROOT/r1/issue-12/env"
mkdir -p "$CLAUDE_BOX_ROOT/implementer/projects/p" "$CLAUDE_BOX_ROOT/implementer/projects/p/sid-aaa"
: >"$CLAUDE_BOX_ROOT/implementer/projects/p/sid-aaa.jsonl"
mkdir -p "$CLAUDE_BOX_ROOT/reviewer/projects/q"; : >"$CLAUDE_BOX_ROOT/reviewer/projects/q/sid-bbb.jsonl"
: >"$CLAUDE_BOX_ROOT/implementer/projects/p/sid-other.jsonl"

echo "test: a run log that cannot be read stops end-run.sh before it stops, pushes or tears down anything"
# r9 merged #31 (its worktree is on the run branch, so cleanup would remove it), but its log cannot be read.
git -C "$REPO" worktree add -q -b orchestrate-r9 "$WORK/orchwt9" orchestrate-r1
git -C "$REPO" worktree add -q -b issue-31 "$REPO/.worktrees/r9/issue-31" orchestrate-r9
mkrunenv r9 "$WORK/orchwt9"
rl append r9 admitted '{"n":31,"tier":"x"}'; rl append r9 merged '{"n":31,"sha":"ccccccc3"}'
OUT="$(STUB_RUNLOG_FAIL=state bash "$WF/end-run.sh" r9 2>&1)"; RC=$?
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$OUT" "error: cannot read the run log"
assert_equals "no review, no PR" "$(ls "$STUB_LOG.gh" "$STUB_LOG.followup" 2>/dev/null)" ""
if [ -d "$REPO/.worktrees/r9/issue-31" ]; then ok "no worktree removed"; else no "a worktree was torn down on an unread log"; fi
git -C "$REPO" worktree remove --force "$REPO/.worktrees/r9/issue-31"; git -C "$REPO" worktree remove --force "$WORK/orchwt9"
git -C "$REPO" branch -q -D issue-31 orchestrate-r9; rmdir "$REPO/.worktrees/r9"

echo "test: a run with merged slices pushes and opens ONE PR that closes them"
echo sess-a >"$ORCH_RUN_ROOT/r1/owner"
OUT="$(bash "$WF/end-run.sh" r1 2>"$WORK/err")"; RC=$?
assert_equals "exit 0" "$RC" "0"
assert_equals "an ended run is owned by no session" "$(ls "$ORCH_RUN_ROOT/r1/owner" 2>/dev/null)" ""
assert_contains "the PR url" "$OUT" "pr: https://github.com/o/r/pull/7"
G="$(cat "$STUB_LOG.gh")"
assert_contains "gh pr create" "$G" "pr
create"
assert_contains "into the launch branch" "$G" "--base
dev"
assert_contains "from the orchestration branch" "$G" "--head
orchestrate-r1"
assert_contains "titled with the PRD and the slices" "$G" "orchestrate r1: PRD #20, #11, #12"
B="$(cat "$STUB_LOG.body")"
assert_contains "Closes the first merged slice" "$B" "Closes #11"
assert_contains "Closes the second" "$B" "Closes #12"
assert_not_contains "never a held one" "$B" "Closes #13"
assert_contains "the table names outcomes" "$B" "| #13 | three | complex | held: drained: failed / x | - |"
assert_contains "and escalations" "$B" "| #12 | two | trivial | merged bbbbbbb | trivial→standard (review-cap) |"
assert_contains "a | in an escalation reason is escaped" "$B" "| #11 | one | standard | merged aaaaaaa | trivial→standard (a/b) |"
assert_contains "an issue never admitted is not built" "$B" "| #14 | four | standard | not built | - |"
assert_contains "one behind a blocker closed after launch waits for a relaunch" "$B" "| #15 | five | standard | waits for a relaunch (#99 closed after launch) | - |"
assert_contains "but not one still behind an open blocker outside the scope (a relaunch would not build it)" "$B" "| #17 | seven | standard | not built | - |"
assert_contains "the integration review" "$B" "integration review: integration: 0 high"
assert_contains "the preview against the upstream" "$B" "preview vs origin/dev: clean"
assert_contains "the exclude note" "$B" "info/exclude"
assert_contains "follow-up.sh reviewed launch..HEAD" "$(cat "$STUB_LOG.followup")" "--integration r1 $BASE_SHA $(git -C "$ORCH_WT" rev-parse HEAD) $GRAPH"
assert_equals "the branch was pushed" "$(git -C "$UPSTREAM" rev-parse orchestrate-r1)" "$(git -C "$ORCH_WT" rev-parse HEAD)"
assert_not_contains "no session-gc any more" "$OUT" "session-gc"
assert_contains "leftover worker processes of the whole run are reaped" "$(cat "$STUB_LOG.reap")" "r1/"
assert_contains "and the count is reported" "$OUT" "reaped 2 process(es)"
if [ -e "$ORCH_RUN_ROOT/r1/issue-12/env" ]; then no "env file left behind"; else ok "env files removed"; fi
if [ -e "$CLAUDE_BOX_ROOT/implementer/projects/p/sid-aaa.jsonl" ] || [ -e "$CLAUDE_BOX_ROOT/implementer/projects/p/sid-aaa" ]; then
    no "this run's transcript survived"; else ok "this run's transcript removed"; fi
if [ -e "$CLAUDE_BOX_ROOT/reviewer/projects/q/sid-bbb.jsonl" ]; then no "the reviewer's transcript survived"; else ok "the reviewer's transcript removed"; fi
if [ -e "$CLAUDE_BOX_ROOT/implementer/projects/p/sid-other.jsonl" ]; then ok "an unrelated transcript kept"; else no "an unrelated transcript was removed"; fi
assert_contains "and says what it cleaned" "$OUT" "3 worker transcript path(s) removed"

echo "test: merged worker worktrees and branches go; unmerged work stays"
x="$REPO/.worktrees/r1/issue-11"; if [ -e "$x" ]; then no "merged worktree left"; else ok "merged worktree removed"; fi
for br in issue-11 prev/issue-11-r1; do
    if git -C "$REPO" show-ref --verify --quiet "refs/heads/$br"; then no "merged $br left"; else ok "merged $br deleted"; fi
done
for br in issue-13 prev/issue-13-r1; do
    if git -C "$REPO" show-ref --verify --quiet "refs/heads/$br"; then ok "unmerged $br kept"; else no "unmerged $br deleted"; fi
done
if [ -d "$REPO/.worktrees/r1/issue-13" ]; then ok "unmerged worktree kept"; else no "unmerged worktree removed"; fi
if [ -d "$REPO/.worktrees/r1/issue-14" ]; then ok "a worktree failing the containment check is left alone"; else no "a tampered worktree was removed"; fi
if [ -d "$REPO/.worktrees/r1/issue-16" ]; then ok "a reverted fold's worktree is kept"; else no "a reverted fold's worktree was removed"; fi
if git -C "$REPO" show-ref --verify --quiet refs/heads/prev/issue-18-r1; then ok "a reverted fold's prev/ branch is kept with issue-N gone"; else no "a reverted fold's prev/ branch was deleted (issue-18 gone)"; fi
assert_contains "and the counts are reported" "$OUT" "worktrees/branches: 3 removed, 5 kept"

assert_not_contains "on the default branch, no close warning" "$OUT" "will NOT close"
assert_not_contains "a clean cleanup does not claim a failure" "$OUT" "FAILED"

echo "test: a PR into a non-default branch says loudly that GitHub will not close the slices"
git -C "$UPSTREAM" update-ref -d refs/heads/orchestrate-r1
OUT="$(STUB_DEFAULT=main bash "$WF/end-run.sh" r1 2>/dev/null)"
assert_contains "in the output" "$OUT" "GitHub will NOT close #11, #12"
assert_contains "and atop the PR body" "$(head -1 "$STUB_LOG.body")" "targets dev, not the default branch main"

echo "test: nothing merged — no push, no PR, and it says so"
ORCH2="$WORK/orch2"; git -C "$REPO" worktree add -q -b orchestrate-r2 "$ORCH2" dev
mkrunenv r2 "$ORCH2"
rl append r2 admitted '{"n":11,"tier":"x"}'; rl append r2 held '{"n":11,"why":"plan failed"}'
: >"$STUB_LOG.gh"
OUT="$(bash "$WF/end-run.sh" r2 2>/dev/null)"
assert_contains "no PR" "$OUT" "pr: none — nothing merged"
assert_equals "gh never called" "$(cat "$STUB_LOG.gh")" ""
assert_contains "no integration review either" "$OUT" "integration review: nothing merged"

echo "test: no origin remote — the work stays on the branch, and it says so"
REPO3="$WORK/repo3"; git init -q -b dev "$REPO3"
git -C "$REPO3" config user.email t@t.t; git -C "$REPO3" config user.name t
printf 'x\n' >"$REPO3/f"; mkdir "$REPO3/.orchestrate"
printf '#!/usr/bin/env bash\necho "$* ${DATABASE_URL:-noenv}" >>"$STUB_LOG.teardown"\n( : >&9 ) 2>/dev/null && echo "fd 9 leaked" >>"$STUB_LOG.fd9"\n[ "$2" != 12 ]\n' >"$REPO3/.orchestrate/teardown.sh"
git -C "$REPO3" add f .orchestrate; git -C "$REPO3" commit -qm init
ORCH3="$WORK/orch3"; git -C "$REPO3" worktree add -q -b orchestrate-r3 "$ORCH3" dev
printf 'b\n' >"$ORCH3/b"; git -C "$ORCH3" add b; git -C "$ORCH3" -c user.email=t@t.t -c user.name=t commit -qm m
mkrunenv r3 "$ORCH3"; sed -i "s|^BASE_REPO=.*|BASE_REPO=$REPO3|; s|^BASE_SHA=.*|BASE_SHA=$(git -C "$REPO3" rev-parse dev)|" "$ORCH_RUN_ROOT/r3/run.env"
(cd "$REPO3" && bash "$WF/run-log.sh" append r3 merged '{"n":11,"sha":"c"}' >/dev/null)
mkdir -p "$ORCH_RUN_ROOT/r3/issue-11" "$ORCH_RUN_ROOT/r3/issue-12" "$ORCH_RUN_ROOT/r3/issue-13"; printf 'DATABASE_URL=pg-11\0' >"$ORCH_RUN_ROOT/r3/issue-11/env"
# #12 is still in flight with a live module (as start_module starts it: own group, pid recorded);
# #13 is in flight too, but its recorded pid now belongs to an unrelated group leader.
for n in 12 13; do (cd "$REPO3" && bash "$WF/run-log.sh" append r3 admitted "{\"n\":$n,\"tier\":\"x\"}" >/dev/null); done
printf '#!/usr/bin/env bash\ntrap "echo stopped >>$STUB_LOG.order; exit" TERM\nsleep 600 & wait\n' >"$WF/run-issue.sh"
: >"$STUB_LOG.order"
set -m; bash "$WF/run-issue.sh" standard 12 - "$ORCH_RUN_ROOT/r3/issue-12" & LEADER=$!; sleep 300 & STRANGER=$!; set +m
printf '%s\n' "$LEADER" >"$ORCH_RUN_ROOT/r3/issue-12/pid"; printf '%s\n' "$STRANGER" >"$ORCH_RUN_ROOT/r3/issue-13/pid"
OUT="$(bash "$WF/end-run.sh" r3 2>/dev/null)"
assert_contains "names the gap" "$OUT" "pr: none — no origin remote"

echo "test: the repo's teardown.sh runs once per issue with a run dir; a failure is reported"
assert_equals "called with runid, issue and worktree, in order — with that issue's provisioned env" "$(cat "$STUB_LOG.teardown")" \
    "r3 11 $REPO3/.worktrees/r3/issue-11 pg-11
r3 12 $REPO3/.worktrees/r3/issue-12 noenv
r3 13 $REPO3/.worktrees/r3/issue-13 noenv"
assert_contains "and the failure is counted" "$OUT" "teardown ran for 2 issue(s), 1 FAILED"

echo "test: an in-flight module is group-killed before cleanup; an unrelated process is not"
if kill -0 "$LEADER" 2>/dev/null && [ -n "$(tr -d '\0' <"/proc/$LEADER/cmdline" 2>/dev/null)" ]; then no "the live module survived end-run"; else ok "the live module was stopped"; fi
if kill -0 "$STRANGER" 2>/dev/null; then ok "the unrelated process lives"; else no "a reused pid was killed"; fi
assert_contains "and the stop is reported" "$OUT" "cleanup: 1 module(s) stopped; reaped"
assert_equals "modules are stopped BEFORE the integration review (nothing may fold after it)" "$(cat "$STUB_LOG.order")" "stopped
review"
assert_equals "teardown runs without the run lock's fd 9" "$(cat "$STUB_LOG.fd9" 2>/dev/null)" ""

echo "test: end-run takes the run lock — a busy run is an error to retry, and nothing is pushed"
(exec 9>"$ORCH_RUN_ROOT/r1/.lock"; flock 9; sleep 3) &
LOCKER=$!
sleep 0.5
: >"$STUB_LOG.gh"
OUT="$(ORCH_LOCK_WAIT=0 bash "$WF/end-run.sh" r1 2>&1)"; RC=$?
assert_equals "exit 1" "$RC" "1"
assert_contains "busy, retry" "$OUT" "error: run r1 is busy"
assert_equals "gh never called" "$(cat "$STUB_LOG.gh")" ""
wait "$LOCKER"

echo "test: a merge whose post-fold check has not passed never reaches the PR"
git -C "$REPO" worktree add -q -b orchestrate-r7 "$WORK/orchwt7" dev
git -C "$REPO" worktree add -q -b issue-50 "$WORK/wt50" dev
: >"$WORK/wt50/f50"; git -C "$WORK/wt50" add f50; git -C "$WORK/wt50" -c user.email=t@t.t -c user.name=t commit -qm fifty
git -C "$REPO" worktree remove "$WORK/wt50"
git -C "$WORK/orchwt7" -c user.email=t@t.t -c user.name=t merge -q --no-ff --no-edit issue-50
mkrunenv r7 "$WORK/orchwt7"
rl append r7 admitted '{"n":50,"tier":"x"}'
mkdir -p "$ORCH_RUN_ROOT/r7/issue-50"; echo unchecked >"$ORCH_RUN_ROOT/r7/issue-50/paused"
git -C "$REPO" rev-parse dev >"$ORCH_RUN_ROOT/r7/issue-50/check.base"
: >"$STUB_LOG.gh"
OUT="$(bash "$WF/end-run.sh" r7 2>&1)"; RC=$?
assert_equals "exit 0" "$RC" "0"
assert_equals "the unchecked merge is off the run branch" "$(git -C "$WORK/orchwt7" rev-parse HEAD)" "$(git -C "$REPO" rev-parse dev)"
assert_equals "nothing pushed to a PR" "$(cat "$STUB_LOG.gh")" ""
assert_equals "the issue's work is kept" "$(git -C "$REPO" show-ref --verify --quiet refs/heads/issue-50 && echo yes)" "yes"

echo "test: end-run does not drop an unchecked merge when logged-merged work sits above it"
git -C "$REPO" worktree add -q -b orchestrate-r8x "$WORK/orch8x" dev
for n in 60 61; do
    git -C "$REPO" worktree add -q -b "issue-$n" "$WORK/wt$n" dev
    : >"$WORK/wt$n/f$n"; git -C "$WORK/wt$n" add "f$n"; git -C "$WORK/wt$n" -c user.email=t@t.t -c user.name=t commit -qm "$n"
    git -C "$REPO" worktree remove "$WORK/wt$n"
    git -C "$WORK/orch8x" -c user.email=t@t.t -c user.name=t merge -q --no-ff --no-edit "issue-$n"
done
mkrunenv r8x "$WORK/orch8x"; sed -i 's/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r8x/' "$ORCH_RUN_ROOT/r8x/run.env"
rl append r8x admitted '{"n":60,"tier":"x"}'
rl append r8x admitted '{"n":61,"tier":"x"}'; rl append r8x merged "{\"n\":61,\"sha\":\"$(git -C "$WORK/orch8x" rev-parse HEAD)\"}"
mkdir -p "$ORCH_RUN_ROOT/r8x/issue-60"; echo post-fold >"$ORCH_RUN_ROOT/r8x/issue-60/paused"
git -C "$REPO" rev-parse dev >"$ORCH_RUN_ROOT/r8x/issue-60/check.base"
BEFORE="$(git -C "$WORK/orch8x" rev-parse HEAD)"; : >"$STUB_LOG.gh"
OUT="$(bash "$WF/end-run.sh" r8x 2>&1)"; RC=$?
assert_equals "exit 1" "$RC" "1"
assert_contains "names the landed issue" "$OUT" "#61 landed above #60's merge"
assert_equals "the branch is untouched" "$(git -C "$WORK/orch8x" rev-parse HEAD)" "$BEFORE"
assert_equals "no PR" "$(cat "$STUB_LOG.gh")" ""
git -C "$WORK/orch8x" -c user.email=t@t.t -c user.name=t revert -m 1 --no-edit HEAD~1 >/dev/null
OUT="$(bash "$WF/end-run.sh" r8x 2>&1)"; RC=$?
assert_equals "once reverted, it finishes" "$RC" "0"
assert_equals "#61's work is in what it ships" "$(ls "$WORK/orch8x/f61")" "$WORK/orch8x/f61"

echo "test: bad usage fails loud"
bash "$WF/end-run.sh" >/dev/null 2>&1; assert_equals "no runid" "$?" "1"
bash "$WF/end-run.sh" nope >/dev/null 2>&1; assert_equals "unlaunched run" "$?" "1"

echo "test: --adhoc skips the final review, titles the PR for the one issue and drops the run worktree"
# one_issue_run <runid> <event> <payload> — a run whose branch carries one commit, issue #11 logged as <event>
one_issue_run() {
    git -C "$REPO" worktree add -q -b "orchestrate-$1" "$WORK/wt-$1" dev
    mkrunenv "$1" "$WORK/wt-$1"
    rl append "$1" admitted '{"n":11,"tier":"x"}'
    rl append "$1" "$2" "$3"
}
one_issue_run a1 merged '{"n":11,"sha":"ddddddd4"}'
: >"$WORK/wt-a1/adhoc"; git -C "$WORK/wt-a1" add adhoc; git -C "$WORK/wt-a1" -c user.email=t@t.t -c user.name=t commit -qm a
: >"$STUB_LOG.followup"
OUT="$(bash "$WF/end-run.sh" a1 --adhoc 2>&1)"; RC=$?
assert_equals "exit 0" "$RC" "0"
assert_equals "no final review" "$(cat "$STUB_LOG.followup")" ""
assert_contains "and it says so" "$OUT" "integration review: skipped"
assert_contains "titled for the issue" "$(cat "$STUB_LOG.gh")" "adhoc: one (#11)"
assert_contains "says the run worktree went and its branch stays" "$OUT" "; run worktree $WORK/wt-a1 removed (branch orchestrate-a1 stays)"
assert_contains "Closes it" "$(cat "$STUB_LOG.body")" "Closes #11"
if [ -e "$WORK/wt-a1" ]; then no "run worktree left behind"; else ok "run worktree removed once pushed"; fi
if git -C "$REPO" show-ref --verify --quiet refs/heads/orchestrate-a1; then ok "its branch stays"; else no "run branch deleted"; fi

one_issue_run a2 held '{"n":11,"why":"gave up"}'
OUT="$(bash "$WF/end-run.sh" a2 --adhoc 2>&1)"
if [ -e "$WORK/wt-a2" ]; then no "an abandoned run's empty worktree left"; else ok "a run with nothing merged drops its worktree too"; fi

one_issue_run a3 merged '{"n":11,"sha":"eeeeeee5"}'
: >"$WORK/wt-a3/adhoc3"; git -C "$WORK/wt-a3" add adhoc3; git -C "$WORK/wt-a3" -c user.email=t@t.t -c user.name=t commit -qm a
git -C "$REPO" remote set-url origin "$WORK/no-such-remote.git"
OUT="$(bash "$WF/end-run.sh" a3 --adhoc 2>&1)"
git -C "$REPO" remote set-url origin "$UPSTREAM"
assert_contains "the push failed" "$OUT" "pr: none — push failed"
if [ -d "$WORK/wt-a3" ]; then ok "unpushed work keeps its worktree"; else no "unpushed work's worktree removed"; fi

OUT="$(bash "$WF/end-run.sh" a3 --nope 2>&1)"; RC=$?
assert_equals "an unknown flag is refused" "$RC" "1"
assert_contains "with usage" "$OUT" "usage: end-run.sh <runid> [--adhoc]"

echo "test: --adhoc removes a locked run worktree, and keeps the run owned until the PR is up"
one_commit() { : >"$WORK/wt-$1/f-$1"; git -C "$WORK/wt-$1" add "f-$1"; git -C "$WORK/wt-$1" -c user.email=t@t.t -c user.name=t commit -qm "$1"; }
one_issue_run a4 merged '{"n":11,"sha":"fffffff6"}'; one_commit a4
git -C "$REPO" worktree lock "$WORK/wt-a4"
echo sess-a >"$ORCH_RUN_ROOT/a4/owner"; : >"$STUB_LOG.owner"
OUT="$(STUB_OWNER="$ORCH_RUN_ROOT/a4/owner" bash "$WF/end-run.sh" a4 --adhoc 2>&1)"
if [ -e "$WORK/wt-a4" ]; then no "locked worktree left"; else ok "unlocked and removed"; fi
assert_equals "still owned while the PR is being opened" "$(cat "$STUB_LOG.owner")" "sess-a"
assert_equals "and no longer once ended" "$(cat "$ORCH_RUN_ROOT/a4/owner" 2>/dev/null)" ""

one_issue_run a5 merged '{"n":11,"sha":"abababa7"}'; one_commit a5
OUT="$(STUB_PR_FAIL=1 bash "$WF/end-run.sh" a5 --adhoc 2>&1)"
assert_contains "gh pr create failed" "$OUT" "pr: none — gh pr create failed"
if [ -d "$WORK/wt-a5" ]; then ok "no PR, so the worktree stays for a rerun"; else no "worktree removed with no PR"; fi
OUT="$(STUB_PR_FAIL=1 STUB_PR_VIEW=https://github.com/o/r/pull/9 bash "$WF/end-run.sh" a5 --adhoc 2>&1)"
assert_contains "a PR that is already open is the PR" "$OUT" "pr: https://github.com/o/r/pull/9"
if [ -e "$WORK/wt-a5" ]; then no "worktree left though the PR is up"; else ok "and the worktree goes"; fi

# a merger's conflict-stop: merge and revert on the run branch, nothing merged
one_issue_run a6 held '{"n":11,"why":"conflict-stop"}'; one_commit a6
git -C "$WORK/wt-a6" -c user.email=t@t.t -c user.name=t revert --no-edit HEAD >/dev/null
OUT="$(bash "$WF/end-run.sh" a6 --adhoc 2>&1)"
if [ -e "$WORK/wt-a6" ]; then no "a given-up run's worktree left"; else ok "given up after a reverted merge: removed"; fi

one_issue_run a7 merged '{"n":11,"sha":"cdcdcdc8"}'; one_commit a7
: >"$WORK/wt-a7/leftover"
OUT="$(bash "$WF/end-run.sh" a7 --adhoc 2>&1)"
assert_contains "a refused removal is reported" "$OUT" "run worktree removal FAILED, kept at $WORK/wt-a7"
if [ -e "$WORK/wt-a7/leftover" ]; then ok "and nothing in it is lost"; else no "the leftover file is gone"; fi

echo "test: an ended --adhoc run records its PR for a driver started late; one with no PR records nothing"
assert_contains "recorded" "$(cat "$ORCH_RUN_ROOT/a4/ended" 2>/dev/null)" "pr: https://github.com/o/r/pull/7"
one_issue_run a8 merged '{"n":11,"sha":"efefefe9"}'; one_commit a8
STUB_PR_FAIL=1 bash "$WF/end-run.sh" a8 --adhoc >/dev/null 2>&1
if [ -e "$ORCH_RUN_ROOT/a8/ended" ]; then no "a failed PR was recorded as the end"; else ok "a failed PR is not the end"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
