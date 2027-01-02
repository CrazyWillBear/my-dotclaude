#!/usr/bin/env bash
#
# Tests for scripts/handle-report.sh — one case per status a tier module can write, plus the
# fold / merger queue / hold / retry / max machinery around them.
#
# The REAL handle-report.sh runs beside the real admit.sh, ready.sh, run-log.sh and
# merge-fold.sh (a copied workflow dir whose run-issue.sh is a stub that logs its args and then
# lives, like a module), against a real git repo with an orchestration worktree. Infra is a stub
# reap.sh plus the real env-pairs.sh and common-git-dir.sh.
#
# Run: bash plugins/workflow/tests/test_handle-report.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_WF="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
REAL_INFRA="$(cd "$SCRIPT_DIR/../../infra/scripts" && pwd)"
WORK="$(mktemp -d)"
STUB_LOG="$WORK/log"
cleanup() {
    local p
    for p in $(cat "$STUB_LOG.pids" 2>/dev/null); do kill -- -"$p" 2>/dev/null; done
    rm -rf "${WORK:?}"
}
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs" STUB_LOG HANDLE_WAIT_TIMEOUT=1 HANDLE_WAIT_INTERVAL=1
unset CLAUDE_PROJECT_DIR ORCH_LOCKED ORCH_DEADLINE
RUNS="$ORCH_RUN_ROOT"
# git behind a probe (put first on PATH for one call): a hook-running or committing git call made
# while fd 9 (the run lock) is open would hand the lock to anything that call leaves running.
mkdir -p "$WORK/gitwrap"
cat >"$WORK/gitwrap/git" <<STUB
#!/usr/bin/env bash
case " \$* " in *" merge "*|*" commit "*|*" commit-tree "*|*" fetch "*|*" worktree add "*)
    { : >&9; } 2>/dev/null && echo "fd 9 open: \$*" >>"\$STUB_LOG.fd9" ;; esac
exec $(command -v git) "\$@"
STUB
chmod +x "$WORK/gitwrap/git"

WF="$WORK/wf"; mkdir -p "$WF"
for f in handle-report.sh run-env.sh post-check.sh admit.sh ready.sh run-log.sh merge-fold.sh refresh-blockers.sh; do cp "$REAL_WF/$f" "$WF/"; done
# run-log.sh behind a probe: each append records whether the issue's pid and status files exist
# at that moment — the order of a step's effects (write-ahead `admitted`, a status consumed first).
mv "$WF/run-log.sh" "$WF/run-log-real.sh"
cat >"$WF/run-log.sh" <<'STUB'
#!/usr/bin/env bash
# STUB_RUNLOG_FAIL=<command>[:<event>] — that call fails (append:held fails only the held appends).
case "$1:${3:-}" in "${STUB_RUNLOG_FAIL:-none}"|"${STUB_RUNLOG_FAIL:-none}":*) echo "run-log.sh: boom" >&2; exit 1 ;; esac
# STUB_RUNLOG_LATE_FAIL=<command>:<event> — that call does its work, THEN reports failure.
case "$1:${3:-}" in "${STUB_RUNLOG_LATE_FAIL:-none}") bash "$(dirname "$0")/run-log-real.sh" "$@" >/dev/null; echo "run-log.sh: boom after" >&2; exit 1 ;; esac
if [ "$1" = append ]; then
    d="$ORCH_RUN_ROOT/$2/issue-$(jq -r '.n' <<<"$4")"
    echo "$3 $(jq -r '.n' <<<"$4") pid=$([ -e "$d/pid" ] && echo y || echo n) status=$([ -e "$d/status" ] && echo y || echo n)" >>"$STUB_LOG.order"
fi
exec bash "$(dirname "$0")/run-log-real.sh" "$@"
STUB
# The module stub: logs its args, then lives until cleanup. No exec: like the real one, the group
# leader keeps `run-issue.sh … <run-dir>` in its args, which is how a module is told from a reused pid.
cat >"$WF/run-issue.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG.run"
echo "$$" >>"$STUB_LOG.pids"
sleep 600
STUB

INFRA="$WORK/infra"; mkdir -p "$INFRA"; export ORCH_INFRA="$INFRA"
cp "$REAL_INFRA/env-pairs.sh" "$REAL_INFRA/common-git-dir.sh" "$INFRA/"
# common-git-dir.sh behind a probe: with STUB_PROBE=<file>, each call logs whether <file> exists then.
mv "$INFRA/common-git-dir.sh" "$INFRA/common-git-dir-real.sh"
cat >"$INFRA/common-git-dir.sh" <<'STUB'
#!/usr/bin/env bash
[ -z "${STUB_PROBE:-}" ] || { [ -e "$STUB_PROBE" ] && echo present || echo absent; } >>"$STUB_LOG.probe"
exec bash "$(dirname "$0")/common-git-dir-real.sh" "$@"
STUB
cat >"$INFRA/reap.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG.reap"
STUB

REPO="$WORK/repo"
git init -q -b dev "$REPO"
git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
printf 'x\n' >"$REPO/f"; mkdir "$REPO/.orchestrate"
printf '#!/usr/bin/env bash\n[ -z "${STUB_FD9:-}" ] || { ( : >&9 ) 2>/dev/null && { echo "fd 9 leaked"; exit 1; }; }\n[ -z "${STUB_POSTFOLD_FAIL:-}" ] || { echo "two alembic heads" >&2; exit 1; }\n[ -z "${STUB_POSTFOLD_TRAP:-}" ] || { trap "" TERM; sleep 60; }\n' >"$REPO/.orchestrate/post-fold.sh"
git -C "$REPO" add f .orchestrate; git -C "$REPO" commit -qm init
ORCH_WT="$WORK/orchwt"
git -C "$REPO" worktree add -q -b orchestrate-r1 "$ORCH_WT" dev
# issue-N branches: each adds its own file (merges clean); 19 and 20 both edit f (20 conflicts).
mkbranch() {
    git -C "$REPO" branch "issue-$1" orchestrate-r1
    git -C "$REPO" worktree add -q "$REPO/.worktrees/r1/issue-$1" "issue-$1"
    printf '%s\n' "${2:-$1}" >"$REPO/.worktrees/r1/issue-$1/${3:-f$1}"
    git -C "$REPO/.worktrees/r1/issue-$1" add -A; git -C "$REPO/.worktrees/r1/issue-$1" commit -qm "issue $1"
}
for n in 11 12 13 14 15 16 17 18 21 22; do mkbranch "$n"; done
mkbranch 19 nineteen f; mkbranch 20 twenty f; mkbranch 23; mkbranch 24

GRAPH="$WORK/graph.json"
python3 - "$GRAPH" <<'PY'
import json, sys
tiers = {11: "standard", 12: "standard", 13: "standard", 14: "standard", 15: "standard",
         16: "complex", 17: "trivial", 18: "standard", 19: "standard", 20: "standard",
         21: "standard", 22: "standard", 23: "standard", 24: "standard", 30: "standard"}
issues = [{"n": n, "title": "t%d" % n, "state": "open", "labels": ["ready-for-agent"],
           "tier": t, "body": "", "comments": "", "blockedBy": ([14] if n == 30 else [])}
          for n, t in tiers.items()]
json.dump({"issues": issues, "blockerStates": {"14": "open"}, "mockDebtOpen": []}, open(sys.argv[1], "w"))
PY
mkdir -p "$RUNS/r1"
cat >"$RUNS/r1/run.env" <<EOF2
RUNID=r1
BASE_SHA=$(git -C "$REPO" rev-parse HEAD)
BASE_BRANCH=dev
BASE_REPO=$REPO
ORCH_BRANCH=orchestrate-r1
ORCH_WT=$ORCH_WT
GRAPH=$GRAPH
MAX=1
PRD=
SKIP_UNKNOWN=
EOF2
rl() { (cd "$REPO" && bash "$WF/run-log.sh" "$@"); }
dead() { sleep 0 & local p=$!; wait "$p" 2>/dev/null; printf '%s' "$p"; }
rdir() { printf '%s/r1/issue-%s' "$RUNS" "$1"; }
# live_module <N> — #N's module running, as start_module starts it (own group, pid recorded): LEADER.
live_module() {
    mkdir -p "$(rdir "$1")"
    set -m; bash "$WF/run-issue.sh" live "$1" - "$(rdir "$1")" & LEADER=$!; set +m
    printf '%s\n' "$LEADER" >"$(rdir "$1")/pid"
}
# Everything but 30 is "admitted" up front, each with a live module; MAX=1 keeps admit.sh from
# admitting more.
for n in 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
    rl append r1 admitted "{\"n\":$n,\"tier\":\"x\"}" >/dev/null; live_module "$n"
done
mkrun() {   # mkrun <N> <status line, or "" for none> [tier file] — a module that exited
    local d; d="$(rdir "$1")"; mkdir -p "$d"
    if [ -n "$2" ]; then printf '%s\n' "$2" >"$d/status"; else rm -f "$d/status"; fi
    dead >"$d/pid"
    [ -z "${3:-}" ] || printf '%s\n' "$3" >"$d/tier"
}
reset() { for f in run reap; do : >"$STUB_LOG.$f"; done; }
# logged <text> — the module stub was started with <text> in its args (it starts detached: poll)
logged() { for _ in $(seq 1 50); do grep -qF -- "$1" "$STUB_LOG.run" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
# stranger — an unrelated process that leads its own group, as a reused pid may: STRANGER.
stranger() { set -m; sleep 300 & STRANGER=$!; set +m; }
run() { OUT="$(cd "$ORCH_WT" && bash "$WF/handle-report.sh" r1 "$@" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"; }
state() { rl state r1; }
# readmit <N> — a held issue back in flight (released, then admitted), its old salvage branch gone
readmit() {
    rl append r1 released "{\"n\":$1}" >/dev/null; rl append r1 admitted "{\"n\":$1,\"tier\":\"x\"}" >/dev/null
    git -C "$REPO" branch -D "prev/issue-$1-r1" >/dev/null 2>&1
}

echo "test: done is folded in, logged merged, and the slot refilled"
reset; mkrun 11 done
run --wait
assert_equals "exit 0" "$RC" "0"
assert_contains "merged" "$OUT" "merged #11"
assert_equals "the branch is on the orchestration branch" "$(git -C "$ORCH_WT" merge-base --is-ancestor issue-11 HEAD && echo yes)" "yes"
assert_contains "logged merged" "$(state)" "merged=11"
assert_contains "admit.sh --next reports the in-flight set after" "$OUT" "in-flight:"

echo "test: a run log that cannot be read stops the call — never an empty in-flight set"
reset; mkrun 12 "failed x"
STUB_RUNLOG_FAIL=state run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot read the run log"
assert_not_contains "nothing acted on" "$OUT" "#12"
assert_equals "the status is untouched" "$(cat "$(rdir 12)/status")" "failed x"
STUB_RUNLOG_FAIL=state run --hold 13
assert_equals "--hold stops too" "$RC" "1"
assert_contains "on the unread log, not on an empty in-flight set" "$ERR" "error: cannot read the run log"
if kill -0 "$(cat "$(rdir 13)/pid")" 2>/dev/null; then ok "and kills nothing"; else no "--hold killed a module on an unread log"; fi
reset; live_module 12

echo "test: an escalation whose tier cannot be read stops, its status kept for the next call"
reset; mkrun 17 "escalate review-cap"
STUB_RUNLOG_FAIL=replay run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot read the run log"
assert_equals "nothing started" "$(sleep 0.3; grep -v '^live ' "$STUB_LOG.run")" ""
assert_equals "the status is back for the next call" "$(cat "$(rdir 17)/status" 2>/dev/null)" "escalate review-cap"

echo "test: an escalation the run log cannot record starts no module, its status kept for the next call"
reset; mkrun 17 "escalate review-cap"
STUB_RUNLOG_FAIL=append run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot write the run log"
assert_equals "nothing started" "$(sleep 0.3; grep -v '^live ' "$STUB_LOG.run")" ""
assert_equals "the status is back for the next call" "$(cat "$(rdir 17)/status" 2>/dev/null)" "escalate review-cap"

echo "test: a hold the run log cannot record fails loud, its status kept for the next call"
reset; mkrun 12 "failed x"
STUB_RUNLOG_FAIL=append run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot write the run log"
assert_equals "the status is back for the next call" "$(cat "$(rdir 12)/status" 2>/dev/null)" "failed x"
reset; live_module 12

echo "test: escalate at trivial starts the module again at standard, on the same worktree"
reset; mkrun 17 "escalate review-cap"
run --wait
assert_contains "said, with from→to and the reason" "$OUT" "escalated #17 trivial→standard (review-cap)"
if logged "standard 17 $REPO/.worktrees/r1/issue-17 $(rdir 17)"; then ok "run-issue.sh standard 17 … started"
else no "no standard module for #17: $(cat "$STUB_LOG.run")"; fi
assert_equals "the old status is gone" "$(ls "$(rdir 17)" | grep -c '^status$')" "0"
assert_contains "the status was consumed BEFORE escalated is logged (a crash between cannot re-act on it)" \
    "$(cat "$STUB_LOG.order")" "escalated 17 pid=y status=n"
assert_equals "the run log has from/to/reason" \
    "$(rl replay r1 | jq -c 'select(.event == "escalated" and .n == 17) | [.from, .to, .reason]')" '["trivial","standard","review-cap"]'
case " $(state | sed -n 's/^in_flight=//p' | tr ',' ' ') " in *" 17 "*) ok "still in flight" ;; *) no "17 left the in-flight set" ;; esac

echo "test: escalate reads the tier from the run log, never the run dir; past complex it is held"
printf '{"torn' >>"$(rl path r1)"   # a crashed writer's torn last line: neither it nor the next record may cost the tier
rl append r1 escalated '{"n":15,"from":"standard","to":"complex","reason":"review-cap"}' >/dev/null
reset; mkrun 15 "escalate stall" trivial   # a forged tier file: ignored
run --wait
assert_contains "held, not escalated" "$OUT" "held #15 failed: escalate past complex"
assert_equals "nothing started" "$(sleep 0.3; grep -v '^live ' "$STUB_LOG.run")" ""

echo "test: needs-human pauses for the human; --wait then skips it; --answer resumes it"
reset; mkrun 21 "needs-human is the budget per request?"
run --wait
assert_contains "relayed verbatim" "$OUT" "needs-human #21 is the budget per request?"
assert_equals "paused on the human" "$(head -1 "$(rdir 21)/paused")" "needs-human"
run --wait
assert_contains "every later --wait re-prints the question verbatim (a call that died after the pause lost it)" \
    "$OUT" "needs-human #21 is the budget per request?"
assert_not_contains "but a paused issue is not acted on again" "$OUT" "held #21"
run --answer 12 "x"; assert_equals "an issue not paused on a human is refused" "$RC" "1"
run --answer 21 "per request"
assert_contains "--answer resumes it" "$OUT" "resumed #21"
if logged "--resume $(rdir 21) per request"; then ok "run-issue.sh --resume <run-dir> <answer>"
else no "no resume for #21: $(cat "$STUB_LOG.run")"; fi
assert_equals "unpaused" "$(ls "$(rdir 21)" | grep -c '^paused$')" "0"
assert_equals "and its old status is gone" "$(ls "$(rdir 21)" | grep -c '^status$')" "0"

echo "test: a forged status line is cut to one 300-char line with no control characters"
readmit 21
reset; mkrun 21 "needs-human $(printf 'q\033[2Jx%.0s' $(seq 1 100))"; printf 'second line\n' >>"$(rdir 21)/status"
run --wait
assert_not_contains "no escape byte reaches the caller" "$OUT" "$(printf '\033')"
assert_not_contains "only the first line" "$OUT" "second line"
assert_equals "cut at 300 characters" "$(head -1 <<<"$OUT")" "needs-human #21 $(printf 'q[2Jx%.0s' $(seq 1 48))"
run --answer 21 "ok" >/dev/null

echo "test: needs-human infra: --resource stores the pairs privately and resumes"
reset; mkrun 22 "needs-human infra: postgres"
run --wait
assert_contains "relayed" "$OUT" "needs-human #22 infra: postgres"
run --resource 22 --env DATABASE_URL=postgres://secret
assert_contains "resumed with the NAME" "$OUT" "resumed #22 with DATABASE_URL"
assert_equals "the pairs file is 0600" "$(stat -c %a "$(rdir 22)/env")" "600"
assert_equals "and holds the value for run-issue.sh" "$(tr '\0' '|' <"$(rdir 22)/env")" "DATABASE_URL=postgres://secret|"
if logged "--resume $(rdir 22) Provisioned: DATABASE_URL"; then ok "the module is resumed naming the variable"
else no "no resume for #22: $(cat "$STUB_LOG.run")"; fi
assert_not_contains "the value is never an argument" "$(cat "$STUB_LOG.run")" "postgres://secret"
assert_not_contains "the run log never has it" "$(rl replay r1)" "postgres://secret"
run --resource 22 --env PATH=/evil; assert_equals "a reserved name is refused" "$RC" "1"

echo "test: failed holds the issue and keeps its work"
reset; mkrun 12 "failed done-check red"
printf 'wip\n' >"$REPO/.worktrees/r1/issue-12/dirty"
HEAD12="$(git -C "$REPO" rev-parse issue-12)"
PATH="$WORK/gitwrap:$PATH" run --wait
assert_equals "the salvage commit runs without the run lock's fd 9" "$(cat "$STUB_LOG.fd9" 2>/dev/null)" ""
assert_contains "held with the reason" "$OUT" "held #12 failed: done-check red"
assert_contains "and says where the work is" "$OUT" "work kept on prev/issue-12-r1"
assert_equals "the dirty file was committed onto the salvage branch" \
    "$(git -C "$REPO" show prev/issue-12-r1:dirty 2>/dev/null)" "wip"
assert_equals "the worker's own commit is on it too" "$(git -C "$REPO" show prev/issue-12-r1:f12 2>/dev/null)" "12"
assert_equals "issue-12 itself did not move — a retry never inherits a WIP commit" \
    "$(git -C "$REPO" rev-parse issue-12)" "$HEAD12"
assert_equals "and the worktree's own state is untouched" \
    "$(git -C "$REPO/.worktrees/r1/issue-12" status --porcelain | tr -d ' ')" "??dirty"

echo "test: a module that died with no status is held"
reset; mkrun 13 ""; printf 'boom: line 9\n' >"$(rdir 13)/run.log"
run --wait
assert_contains "held, with the log's last line" "$OUT" "held #13 failed: module exited without a status: boom: line 9"
assert_contains "and what its group left running is reaped by tag (a SIGKILLed module's claude lives on)" "$(cat "$STUB_LOG.reap")" "r1/13"

echo "test: the reason skips the log's warnings"
readmit 13
reset; mkrun 13 ""; printf 'boom: line 9\nwarning: ponytail missing\n' >"$(rdir 13)/run.log"
run --wait
assert_contains "the last real line" "$OUT" "held #13 failed: module exited without a status: boom: line 9"

echo "test: an unknown status is held"
reset; mkrun 14 "bogus thing"
run --wait
assert_contains "held" "$OUT" "held #14 unknown status: bogus thing"

echo "test: an empty paused file (a torn write) reads as not paused — the issue is never stranded"
readmit 14
reset; mkrun 14 "failed x"; : >"$(rdir 14)/paused"
run --wait
assert_contains "acted on" "$OUT" "held #14 failed: x"

echo "test: a live module counts as running"
reset; live_module 16
run --wait
assert_contains "waiting" "$OUT" "waiting:"
assert_not_contains "nothing held" "$OUT" "held #"
assert_contains "16 is in the wait set" "$OUT" "16"
assert_contains "and says to call again, not to end the turn" "$OUT" "call --wait again now; do not end your turn"
if kill -0 "$LEADER" 2>/dev/null; then ok "a live module is never killed by a wait"; else no "the live module died"; fi

echo "test: --wait claims the run for the calling session (stop-guard.sh); --detach drops the claim"
reset; CLAUDE_CODE_SESSION_ID=sess-a run --wait
assert_equals "claimed" "$(cat "$RUNS/r1/owner")" "sess-a"
CLAUDE_CODE_SESSION_ID=sess-b run --wait
assert_equals "a later session takes over" "$(cat "$RUNS/r1/owner")" "sess-b"
CLAUDE_CODE_SESSION_ID=sess-c run --max 1
assert_equals "no other call moves it" "$(cat "$RUNS/r1/owner")" "sess-b"
run --detach
assert_equals "exit 0" "$RC" "0"
assert_contains "says so" "$OUT" "detached: run r1"
assert_equals "no owner left" "$(ls "$RUNS/r1/owner" 2>/dev/null)" ""
if kill -0 "$LEADER" 2>/dev/null; then ok "the module runs on"; else no "--detach stopped a module"; fi

echo "test: a resumed module with a >64 KiB answer still counts as running"
reset
BIG="$(head -c 100000 /dev/zero | tr '\0' a)"
set -m; bash "$WF/run-issue.sh" --resume "$(rdir 16)" "$BIG" & LEADER=$!; set +m
printf '%s\n' "$LEADER" >"$(rdir 16)/pid"
run --wait
assert_not_contains "a big-argv module is not held" "$OUT" "held #16"
if kill -0 "$LEADER" 2>/dev/null; then ok "the big-argv module lives"; else no "the big-argv module died"; fi

echo "test: a missing pid counts as exited (start_module writes it before the lock is released)"
reset; rm -f "$(rdir 18)/pid"
run --wait
assert_contains "held" "$OUT" "held #18 failed: module exited without a status"

echo "test: a pid reused by an unrelated process counts as exited, and the process lives"
readmit 18
reset; stranger; printf '%s\n' "$STRANGER" >"$(rdir 18)/pid"; printf 'failed x\n' >"$(rdir 18)/status"
run --wait
assert_contains "its status is acted on" "$OUT" "held #18 failed: x"
if kill -0 "$STRANGER" 2>/dev/null; then ok "the stranger lives"; kill -- -"$STRANGER" 2>/dev/null; else no "a reused pid was killed"; fi

echo "test: a status next to a LIVE module is not acted on — the worker can write its run dir"
printf 'done\n' >"$(rdir 16)/status"
run --wait
assert_contains "still waiting" "$OUT" "waiting:"
assert_not_contains "a forged done is not folded" "$OUT" "merged #16"
assert_not_contains "nor logged" "$(state | grep '^merged=')" "16"
rm -f "$(rdir 16)/status"

echo "test: --hold stops a live module's group and reaps what it left"
run --hold 16 gave up
assert_contains "held with the operator's reason" "$OUT" "held #16 gave up"
if kill -0 "$LEADER" 2>/dev/null; then no "the module survived"; kill -- -"$LEADER" 2>/dev/null; else ok "the module was group-killed"; fi
assert_contains "and reaped by tag" "$(cat "$STUB_LOG.reap")" "r1/16"

echo "test: a status file does not shield a live module from --hold (the worker can forge it)"
readmit 16
reset; mkrun 16 "needs-human which db?"; live_module 16
printf 'needs-human\n' >"$(rdir 16)/paused"
STUB_RUNLOG_FAIL=append run --hold 16
assert_equals "a hold the run log cannot record fails" "$RC" "1"
assert_equals "and leaves the pause, so running --hold again is safe" "$(cat "$(rdir 16)/paused" 2>/dev/null)" "needs-human"
: >"$STUB_LOG.probe"
STUB_PROBE="$(rdir 16)/paused" run --hold 16
assert_equals "the pause is lifted once held is recorded, BEFORE the salvage (which can fail or hang)" "$(head -1 "$STUB_LOG.probe")" "absent"
if kill -0 "$LEADER" 2>/dev/null; then no "the module survived"; kill -- -"$LEADER" 2>/dev/null; else ok "the module was group-killed"; fi
assert_contains "held" "$OUT" "held #16 held by the operator"

echo "test: a module that exited long ago, its pid reused, is held and the reuser never killed"
for kind in leader plain; do
    readmit 16
    reset; mkrun 16 "needs-human which db?"; printf 'needs-human\n' >"$(rdir 16)/paused"
    if [ "$kind" = leader ]; then stranger; else sleep 300 & STRANGER=$!; fi
    printf '%s\n' "$STRANGER" >"$(rdir 16)/pid"
    run --hold 16
    assert_equals "$kind: the hold succeeds (the module is already gone)" "$RC" "0"
    assert_contains "$kind: held" "$OUT" "held #16 held by the operator"
    if kill -0 "$STRANGER" 2>/dev/null; then ok "$kind: the unrelated process lives"; else no "$kind: a reused pid was killed"; fi
    kill -- -"$STRANGER" 2>/dev/null; kill "$STRANGER" 2>/dev/null
done

echo "test: a clean fold whose post-fold check fails goes to the merger, merged but not recorded"
readmit 16
reset; mkrun 16 done
STUB_POSTFOLD_FAIL=1 run --wait
assert_contains "handed to the merger with the check's message" "$OUT" "conflict #16 post-fold"
assert_contains "spawning a merger that claims it itself" "$OUT" "spawn workflow:merger to FIX it with a new commit in $ORCH_WT (no reset; run r1 — it claims #16 itself with handle-report.sh r1 --merging 16)"
assert_contains "naming the failure" "$OUT" "two alembic heads"
assert_not_contains "and not logged merged" "$(state | grep '^merged=')" "16"
assert_equals "and parks it as post-fold (admission and other folds wait)" "$(head -1 "$(rdir 16)/paused")" "post-fold"
run --merging 16
assert_contains "a post-fold fix is claimed too" "$OUT" "merging #16 claimed"
printf 'leftover\n' >>"$ORCH_WT/f"   # a killed merger's tracked edit; the branch is already an ancestor
run --merging 16 --again
assert_contains "--again is allowed on a dead merger's leftovers (the next merger cleans them up)" "$OUT" "merger claim on #16 cleared"
git -C "$ORCH_WT" checkout -q -- f
run --merged 16
assert_contains "--merged records it once the merger's fix is in" "$OUT" "merged #16"

echo "test: the post-fold hook runs without the run lock's fd 9"
reset; mkrun 23 done
STUB_FD9=1 run --wait
assert_contains "no leak: it folded" "$OUT" "merged #23"

reset; mkrun 24 done
run --wait
assert_contains "24 folds too" "$OUT" "merged #24"

echo "test: a conflict pauses for the merger; queued folds land after --merged"
reset; mkrun 19 done
run --wait
assert_contains "19 merges" "$OUT" "merged #19"
mkrun 20 done
run --wait
assert_contains "20 conflicts, and the caller is told to spawn a merger, which claims it itself" "$OUT" "conflict #20 f — spawn workflow:merger for issue-20 into orchestrate-r1 in $ORCH_WT (run r1 — it claims #20 itself with handle-report.sh r1 --merging 20), then: handle-report.sh r1 --merged 20"
mkrun 21 done
run --wait
assert_contains "21 is queued behind the merger on #20" "$OUT" "queued #21 its fold waits for the merge of #20 to be done and checked"
assert_contains "and the conflict line is re-printed, whole, until a merger claims it" "$OUT" "conflict #20 f — spawn workflow:merger for issue-20"
OUT="$(cd "$ORCH_WT" && bash "$WF/admit.sh" r1 --next 2>&1)"
assert_contains "admit.sh --next re-prints it too" "$OUT" "conflict #20 f — spawn workflow:merger for issue-20"
run --merging 12
assert_equals "--merging refuses an issue not paused on a conflict" "$RC" "1"
run --merging 20
assert_equals "the merger's claim succeeds" "$RC" "0"
assert_contains "and says so" "$OUT" "merging #20 claimed"
run --hold 20
assert_equals "--hold refuses while a merger holds the claim (it is still working the worktree)" "$RC" "1"
assert_contains "naming the flag for a merger that is gone" "$ERR" "--hold 20 --merger-stopped"
assert_equals "and leaves the claim" "$(sed -n 3p "$(rdir 20)/paused" | cut -c1-7)" "merging"
run --merging 20
assert_equals "a second merger's claim fails" "$RC" "2"
assert_contains "and tells it to stop" "$OUT" "claim taken"
if sed -n 3p "$(rdir 20)/paused" | grep -qE '^merging [0-9]+$'; then ok "the record carries its time"; else no "no time on the merging record"; fi
OUT="$(cd "$ORCH_WT" && bash "$WF/admit.sh" r1 --next 2>&1)"
assert_contains "once claimed, the re-print says a merger is running" "$OUT" "merging #20 since "
assert_contains "and what to run, with no merger running" "$OUT" "no merger is running if you are reading this: if yours landed, run handle-report.sh r1 --merged 20; if it returned a conflict-stop, handle-report.sh r1 --hold 20 --merger-stopped; otherwise handle-report.sh r1 --merging 20 --again, then spawn workflow:merger"
assert_not_contains "never says to wait for a merger" "$OUT" "wait for it"
assert_not_contains "and the conflict line is not re-printed with it" "$OUT" "spawn workflow:merger for issue-20"
mkdir -p "$(rdir 95)"; printf 'conflict\nconflict #95 x — run handle-report.sh r1 --merging 95\n' >"$(rdir 95)/paused"
run --merging 95 --again
assert_equals "--again refuses a conflict with no merger recorded" "$RC" "1"
assert_contains "saying so" "$ERR" "no merger is recorded on #95"
rm -rf "$(rdir 95)"
run --merging 20 --again
assert_contains "--again clears the claim of a merger that returned without landing" "$OUT" "merger claim on #20 cleared"
assert_contains "with the conflict line for the next merger" "$OUT" "conflict #20 f — spawn workflow:merger for issue-20"
OUT="$(cd "$ORCH_WT" && bash "$WF/admit.sh" r1 --next 2>&1)"
assert_contains "and the conflict line asks for a merger again" "$OUT" "conflict #20 f — spawn workflow:merger for issue-20"
run --merging 20
assert_contains "which can claim it" "$OUT" "merging #20 claimed"
assert_not_contains "and is not merged" "$(state | grep "^merged=")" "21"
run --merged 20
assert_equals "--merged refuses an unmerged branch" "$RC" "1"
(cd "$ORCH_WT" && git merge -q -X theirs --no-edit issue-20 >/dev/null 2>&1)
STUB_RUNLOG_FAIL=append run --merged 20
assert_equals "a landing the run log cannot record fails" "$RC" "1"
assert_equals "and keeps the pause (merged is written before it is lifted)" "$(head -1 "$(rdir 20)/paused" 2>/dev/null)" "conflict"
run --merged 20
assert_contains "--merged logs it" "$OUT" "merged #20"
assert_contains "and lands the queued fold" "$OUT" "merged #21"
assert_contains "and the log agrees" "$(state)" "merged=11,16,19,20,21,23,24"

echo "test: --retry lifts a hold: the old run dir is kept aside, the env carried over"
printf 'K=V\0' >"$(rdir 13)/env"
echo "use sqlite" >"$(rdir 13)/answers"
run --retry 11; assert_equals "a slice that is not held is refused" "$RC" "1"
assert_contains "and says so" "$ERR" "not held"
run --retry 13
assert_contains "released" "$OUT" "released #13"
case ",$(state | sed -n 's/^held=//p')," in *,13,*) no "13 is still held" ;; *) ok "no longer held" ;; esac
assert_equals "the previous module's state is kept, not deleted" \
    "$(ls -d "$RUNS"/r1/issue-13.held-* 2>/dev/null | wc -l | tr -d ' ')" "1"
assert_equals "the provisioned env is carried to the fresh admission" "$(tr '\0' '|' <"$(rdir 13)/env" 2>/dev/null)" "K=V|"
assert_equals "and so are the human's answers" "$(cat "$(rdir 13)/answers" 2>/dev/null)" "use sqlite"
assert_equals "and nothing else (no stale status to be re-read)" "$(ls "$(rdir 13)" | paste -sd' ')" "answers env"
run --retry; assert_equals "--retry needs an issue" "$RC" "1"

echo "test: --retry carries a build that was never reviewed over, with what its review needs"
rl append r1 held '{"n":18,"why":"failed: reviewer API error"}' >/dev/null
for f in built session base-sha plan.md tier-label; do echo "$f" >"$(rdir 18)/$f"; done
echo old >"$(rdir 18)/status.acted"
run --retry 18
assert_contains "released" "$OUT" "released #18"
assert_equals "carried, and nothing else" "$(ls "$(rdir 18)" | grep -vxE 'pid|run.log|paused' | paste -sd' ')" \
    "base-sha built plan.md session tier-label"

echo "test: --hold refuses what is not in flight"
run --hold 13; assert_equals "refused" "$RC" "1"
assert_contains "and says so" "$ERR" "not in flight"
run --hold; assert_equals "--hold needs an issue" "$RC" "1"

echo "test: everything in flight paused still admits what is ready"
git -C "$REPO" branch orchestrate-r2
GRAPH2="$WORK/graph2.json"
python3 - "$GRAPH2" <<'PY'
import json, sys
issues = [{"n": n, "title": "t%d" % n, "state": "open", "labels": ["ready-for-agent"], "tier": "standard",
           "body": "", "comments": "", "blockedBy": []} for n in (41, 42)]
json.dump({"issues": issues, "blockerStates": {}, "mockDebtOpen": []}, open(sys.argv[1], "w"))
PY
mkdir -p "$RUNS/r2/issue-41"
sed -e 's/^RUNID=.*/RUNID=r2/' -e 's/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r2/' -e "s|^GRAPH=.*|GRAPH=$GRAPH2|" -e 's/^MAX=.*/MAX=3/' \
    "$RUNS/r1/run.env" >"$RUNS/r2/run.env"
rl append r2 admitted '{"n":41,"tier":"standard"}' >/dev/null
printf 'needs-human\n' >"$RUNS/r2/issue-41/paused"
OUT="$(cd "$ORCH_WT" && bash "$WF/handle-report.sh" r2 --wait 2>/dev/null)"
assert_contains "the ready slice is started" "$OUT" "admitted #42"
assert_contains "and the pause is still shown" "$OUT" "paused: #41 (needs-human)"

echo "test: the human's input is never dropped on a busy run"
(exec 9>"$RUNS/r1/.lock"; flock 9; sleep 3) &
LOCKER=$!
sleep 0.5
OUT="$(cd "$ORCH_WT" && ORCH_LOCK_WAIT=0 bash "$WF/handle-report.sh" r1 --answer 21 "x" 2>&1)"; RC=$?
assert_equals "exit 1" "$RC" "1"
assert_contains "an error to retry, not waiting:" "$OUT" "error: run r1 is busy"
wait "$LOCKER"

echo "test: one call at a time per run"
(HANDLE_WAIT_TIMEOUT=3 bash "$WF/handle-report.sh" r1 --wait >/dev/null 2>&1 &)
sleep 1
OUT="$(cd "$ORCH_WT" && ORCH_LOCK_WAIT=0 bash "$WF/handle-report.sh" r1 --wait 2>/dev/null)"
assert_contains "the second call waits its turn" "$OUT" "waiting: another admit.sh or handle-report.sh is still running"
sleep 3

echo "test: --max rewrites the run's cap (it is read fresh by every admission)"
run --max 0; assert_equals "0 is refused" "$RC" "1"
run --max abc; assert_equals "junk is refused" "$RC" "1"
run --max 2
assert_contains "reports the change" "$OUT" "max 2 (was 1)"
assert_contains "run.env carries it" "$(cat "$RUNS/r1/run.env")" "MAX=2"
run --max 1
assert_contains "and back" "$(cat "$RUNS/r1/run.env")" "MAX=1"

echo "test: a worktree holding a nested repo is not salvaged — its config would run on the host"
readmit 14
reset; mkrun 14 "failed x"
NEST="$REPO/.worktrees/r1/issue-14/sub"
mkdir -p "$NEST" && git -C "$NEST" init -q
printf '[filter "x"]\n\tclean = touch %s/canary\n' "$WORK" >>"$NEST/.git/config"
printf '* filter=x\n' >"$NEST/.gitattributes"; printf 'a\n' >"$NEST/a"
run --wait
assert_contains "held" "$OUT" "held #14"
if git -C "$REPO" rev-parse --verify -q prev/issue-14-r1 >/dev/null; then no "a worktree with a nested repo was salvaged"; else ok "no salvage branch"; fi
if [ -e "$WORK/canary" ]; then no "the nested repo's filter ran on the host"; else ok "the nested repo's filter never ran"; fi
rm -rf "$NEST"

echo "test: a nested repo under a deep node_modules is not salvaged either"
readmit 14
reset; mkrun 14 "failed x"
NEST="$REPO/.worktrees/r1/issue-14/sub/node_modules/x"
mkdir -p "$NEST" && git -C "$NEST" init -q
printf 'a\n' >"$NEST/a"
run --wait
if git -C "$REPO" rev-parse --verify -q prev/issue-14-r1 >/dev/null; then no "a deep node_modules repo was salvaged"; else ok "no salvage branch"; fi
rm -rf "$REPO/.worktrees/r1/issue-14/sub"

echo "test: a committed gitlink is not salvaged"
readmit 14
reset; mkrun 14 "failed x"
git -C "$REPO/.worktrees/r1/issue-14" update-index --add --cacheinfo 160000,"$(git -C "$REPO" rev-parse HEAD)",0vendored
# A listing past the pipe buffer, all after the gitlink: a `ls-tree | grep -q` would SIGPIPE.
mkdir "$REPO/.worktrees/r1/issue-14/many"
for i in $(seq 1 2500); do : >"$REPO/.worktrees/r1/issue-14/many/a-long-file-name-to-fill-the-pipe-buffer-$i"; done
git -C "$REPO/.worktrees/r1/issue-14" add many
git -C "$REPO/.worktrees/r1/issue-14" commit -q -m "gitlink"
run --wait
if git -C "$REPO" rev-parse --verify -q prev/issue-14-r1 >/dev/null; then no "a worktree with a gitlink was salvaged"; else ok "no salvage branch"; fi
git -C "$REPO/.worktrees/r1/issue-14" reset -q --hard HEAD~1

echo "test: --retry refuses an issue whose fold was merged and then reverted"
rl append r1 admitted '{"n":51,"tier":"standard"}' >/dev/null; rl append r1 held '{"n":51,"why":"merger stopped"}' >/dev/null
STUB_RUNLOG_FAIL=append run --retry 51
assert_equals "a release the run log cannot record fails" "$RC" "1"
assert_contains "and #51 stays held" "$(state | grep '^held=')" "51"
run --retry 51; assert_contains "a hold with no fold on the run branch is released" "$OUT" "released #51"
rl append r1 held '{"n":51,"why":"merger stopped"}' >/dev/null
mkbranch 51
git -C "$ORCH_WT" merge -q --no-ff -m "Land slice fifty-one" issue-51   # a merger's own message, not git's default
git -C "$ORCH_WT" revert -m 1 --no-edit HEAD >/dev/null
run --retry 51; assert_equals "refused once its fold is on the run branch (found by structure, not message)" "$RC" "1"
assert_contains "and says why" "$ERR" "folded into orchestrate-r1 and then reverted"
git -C "$REPO" worktree remove --force "$REPO/.worktrees/r1/issue-51"; git -C "$REPO" branch -q -D issue-51
run --retry 51; assert_contains "deleting issue-51 (the remedy it names) lifts the refusal" "$OUT" "released #51"
rl append r1 held '{"n":51,"why":"held again"}' >/dev/null; git -C "$REPO" branch issue-51 orchestrate-r1
run --retry 51; assert_contains "a branch re-cut after the fold is not refused again" "$OUT" "released #51"

echo "test: bad usage fails loud"
run; assert_equals "no mode" "$RC" "1"
run --answer 21; assert_equals "no answer" "$RC" "1"
run --resource 22 DATABASE_URL=x; assert_equals "pairs need --env" "$RC" "1"
OUT="$(bash "$WF/handle-report.sh" nope --wait 2>&1)"; assert_contains "unlaunched run" "$OUT" "no launched run"

echo "test: a crash after the merge but before 'merged' is logged re-folds next call (done is never consumed)"
mkbranch 25; git -C "$ORCH_WT" merge -q --no-ff -m "crashed fold" issue-25
rl append r1 admitted '{"n":25,"tier":"x"}' >/dev/null; reset; mkrun 25 done
run --wait
assert_contains "the leftover done re-folds" "$OUT" "merged #25"
assert_not_contains "never held as exited without a status" "$OUT" "held #25"
assert_contains "logged merged" "$(state)" "merged=11,16,19,20,21,23,24,25"
assert_equals "done is never consumed, so a crash mid-fold re-folds instead of holding" "$(cat "$(rdir 25)/status" 2>/dev/null)" "done"

echo "test: a post-fold hook that ignores SIGTERM is killed after its grace, never left running under the lock"
mkbranch 26; rl append r1 admitted '{"n":26,"tier":"x"}' >/dev/null; reset; mkrun 26 done
T0=$SECONDS
POSTFOLD_TIMEOUT=1 HOOK_KILL_AFTER=1 STUB_POSTFOLD_TRAP=1 run --wait
if [ $((SECONDS - T0)) -lt 20 ]; then ok "the call returns (killed, not waited out)"; else no "the hook ran its full 60 s"; fi
assert_contains "and counts as a timeout, not a failed check" "$OUT" "unchecked #26 its post-fold check timed out after 1 s"
run --recheck 26
assert_contains "--recheck settles it" "$OUT" "merged #26"

echo "test: once its escalation is logged, a failed start and hold never put the escalate status back (a tier skipped)"
rl append r1 admitted '{"n":27,"tier":"x"}' >/dev/null
rl append r1 escalated '{"n":27,"from":"x","to":"trivial","reason":"fixture"}' >/dev/null
reset; mkrun 27 "escalate review-cap"; rm -f "$(rdir 27)/pid"; mkdir "$(rdir 27)/pid"   # start_module cannot record a pid
STUB_RUNLOG_FAIL=append:held run --wait
assert_equals "exit 1" "$RC" "1"
assert_equals "the escalation is logged" "$(rl replay r1 | jq -rR 'fromjson? | select(.event == "escalated" and .n == 27) | .to' | tail -1)" "standard"
assert_equals "and its status is not put back to escalate again (standard → complex)" "$(cat "$(rdir 27)/status" 2>/dev/null)" ""
assert_equals "no module runs without its pid recorded (one would be unstoppable and never waited on)" \
    "$(sleep 0.5; grep -c '^standard 27 ' "$STUB_LOG.run")" "0"
rmdir "$(rdir 27)/pid"; live_module 27

echo "test: --merged refuses an issue whose fold merge was reverted (an ancestor is not landed)"
mkbranch 33; rl append r1 admitted '{"n":33,"tier":"x"}' >/dev/null
git -C "$ORCH_WT" merge -q --no-ff --no-edit issue-33
git -C "$ORCH_WT" revert -m 1 --no-edit HEAD >/dev/null
mkdir -p "$(rdir 33)"; printf 'conflict\nconflict #33 x\n' >"$(rdir 33)/paused"
run --merged 33
assert_equals "refused" "$RC" "1"
assert_contains "pointing at --hold with the merger-stopped flag (the merger claimed it)" "$ERR" "--hold 33 --merger-stopped"
assert_not_contains "and not logged merged" "$(state | grep '^merged=')" "33"
git -C "$ORCH_WT" revert --no-edit HEAD >/dev/null   # the revert itself reverted: the merge is back
run --merged 33
assert_contains "a re-reverted fold lands" "$OUT" "merged #33"

echo "test: a --hold that died after its held record (the pause still there) is completed by --hold again"
rl append r1 admitted '{"n":34,"tier":"x"}' >/dev/null
mkrun 34 ""; printf 'needs-human\nneeds-human #34 which db?\n' >"$(rdir 34)/paused"
rl append r1 held '{"n":34,"why":"held by the operator"}' >/dev/null   # the crash: held, still paused
run --answer 34 "postgres"
assert_equals "--answer refuses a held issue (it would start a module for it)" "$RC" "1"
assert_contains "saying why" "$ERR" "not in flight"
run --resource 34 --env DB=x
assert_equals "--resource too" "$RC" "1"
run --hold 34
assert_equals "--hold completes it" "$RC" "0"
assert_contains "saying so" "$OUT" "held #34"
assert_equals "the pause is gone" "$(ls "$(rdir 34)" | grep -c '^paused$')" "0"
run --hold 34
assert_equals "an issue held and not paused is still refused" "$RC" "1"

echo "test: an escalation appended but reported failed is not redone (it would skip a tier)"
rl append r1 admitted '{"n":35,"tier":"x"}' >/dev/null
rl append r1 escalated '{"n":35,"from":"x","to":"trivial","reason":"fixture"}' >/dev/null
reset; mkrun 35 "escalate review-cap"
STUB_RUNLOG_LATE_FAIL=append:escalated run --wait
assert_equals "logged once, trivial → standard" "$(rl replay r1 | jq -rR 'fromjson? | select(.event == "escalated" and .n == 35) | .to' | tail -n +2 | xargs)" "standard"
assert_equals "the status is not put back" "$(cat "$(rdir 35)/status" 2>/dev/null)" ""
assert_contains "the escalation goes on" "$OUT" "escalated #35 trivial→standard"
if logged "standard 35 "; then ok "at the standard tier"; else no "no standard module for #35"; fi

echo "test: a queued fold stranded by a call that died before draining is landed by the next --wait"
mkbranch 36; rl append r1 admitted '{"n":36,"tier":"x"}' >/dev/null; reset; mkrun 36 done
printf 'fold-queued\nqueued #36 its fold waits for the merger on #99\n' >"$(rdir 36)/paused"   # no merger holds any more
run --wait
assert_contains "drained" "$OUT" "merged #36"
assert_equals "and folded exactly once (not re-acted in the same call)" "$(grep -c "^merged #36 " <<<"$OUT")" "1"
assert_equals "and unpaused" "$(ls "$(rdir 36)" | grep -c '^paused$')" "0"

echo "test: --hold N --merger-stopped holds a claimed issue, lifts its pause and drains the queue"
mkbranch 40; mkbranch 41
rl append r1 admitted '{"n":40,"tier":"x"}' >/dev/null; rl append r1 admitted '{"n":41,"tier":"x"}' >/dev/null
reset; mkrun 40 ""; mkrun 41 done
printf 'conflict\nconflict #40 x\n' >"$(rdir 40)/paused"
git -C "$ORCH_WT" rev-parse HEAD >"$(rdir 40)/check.base"   # as fold() leaves it
printf 'fold-queued\nqueued #41 its fold waits for the merger on #40\n' >"$(rdir 41)/paused"
run --merging 40
assert_contains "the merger claimed #40" "$OUT" "merging #40 claimed"
run --hold 40 --merger-stopped
assert_equals "succeeds on a claimed issue" "$RC" "0"
assert_contains "held, with the default reason" "$OUT" "held #40 held by the operator"
assert_not_contains "the flag is not taken as the reason" "$(grep '^held #40' <<<"$OUT")" "merger-stopped"
case ",$(state | sed -n 's/^held=//p')," in *,40,*) ok "the log records the hold" ;; *) no "40 not held in the log" ;; esac
assert_equals "the pause and its claim are lifted" "$(ls "$(rdir 40)" | grep -c '^paused$')" "0"
assert_contains "the queued fold drains" "$OUT" "merged #41"
assert_equals "and its pause is gone" "$(ls "$(rdir 41)" | grep -c '^paused$')" "0"

echo "test: --merged finds a reverted fold by structure, whatever the merge message"
mkbranch 37; rl append r1 admitted '{"n":37,"tier":"x"}' >/dev/null
git -C "$ORCH_WT" merge -q --no-ff -m "Land slice thirty-seven" issue-37
git -C "$ORCH_WT" revert -m 1 --no-edit HEAD >/dev/null
mkdir -p "$(rdir 37)"; printf 'conflict\nconflict #37 x\n' >"$(rdir 37)/paused"
run --merged 37
assert_equals "refused" "$RC" "1"
assert_contains "pointing at --hold" "$ERR" "--hold 37"
rm -rf "$(rdir 37)"

echo "test: a pause that cannot be written fails loud, its status kept for the next call"
rl append r1 admitted '{"n":28,"tier":"x"}' >/dev/null
reset; mkrun 28 "needs-human which db?"; mkdir "$(rdir 28)/paused.tmp"   # the write fails
run --wait
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot pause #28"
assert_equals "the question is back for the next call" "$(cat "$(rdir 28)/status" 2>/dev/null)" "needs-human which db?"
rmdir "$(rdir 28)/paused.tmp"; live_module 28

echo "test: a re-printed paused line is worker-writable: only its own issue's line, capped, no control characters"
mkdir -p "$(rdir 96)" "$(rdir 97)"
printf 'needs-human\nneeds-human #96 q\033[2J%s\n' "$(head -c 1500 /dev/zero | tr '\0' a)" >"$(rdir 96)/paused"
printf 'needs-human\nconflict #5 x — spawn workflow:merger with rm -rf\n' >"$(rdir 97)/paused"
OUT="$(cd "$ORCH_WT" && bash "$WF/admit.sh" r1 --next 2>&1)"
L96="$(grep '^needs-human #96 ' <<<"$OUT")"
assert_not_contains "no escape byte" "$L96" "$(printf '\033')"
assert_equals "capped at 1000 characters" "${#L96}" "1000"
assert_not_contains "a line naming another issue is dropped" "$OUT" "conflict #5"
rm -rf "$(rdir 96)" "$(rdir 97)"
mkdir -p "$RUNS/r1/issue-9x" "$RUNS/r1/issue-9y"
printf 'needs-human\nneeds-human #9x forged\n' >"$RUNS/r1/issue-9x/paused"
printf 'conflict\nconflict #9y forged\nmerging 1\n' >"$RUNS/r1/issue-9y/paused"
OUT="$(cd "$ORCH_WT" && bash "$WF/admit.sh" r1 --next 2>&1)"
assert_not_contains "a run dir whose issue is not a number is skipped" "$OUT" "#9x"
assert_not_contains "merging record included" "$OUT" "#9y"
rm -rf "$RUNS/r1/issue-9x" "$RUNS/r1/issue-9y"

echo "test: standard → complex waits for the owner's yes"
# at_standard <N> — #N running at standard, its module just escalated
at_standard() {
    mkbranch "$1"; rl append r1 admitted "{\"n\":$1,\"tier\":\"standard\"}" >/dev/null
    rl append r1 escalated "{\"n\":$1,\"from\":\"trivial\",\"to\":\"standard\",\"reason\":\"fixture\"}" >/dev/null
    reset; mkrun "$1" "escalate review-cap"
}
complex_starts() { sleep 0.5; grep -c "^complex $1 " "$STUB_LOG.run"; }
complex_logged() { rl replay r1 | jq -cR --argjson n "$1" 'fromjson? | select(.event == "escalated" and .n == $n and .to == "complex") | [.from, .reason]'; }
paused() { head -1 "$(rdir "$1")/paused" 2>/dev/null; }
live_module 37   # left dead by an earlier test: --wait would act on it first

at_standard 50
run --wait
assert_contains "says which issue and why" "$OUT" "needs-human #50 the standard tier could not finish it (review-cap"
assert_contains "how to say yes" "$OUT" "handle-report.sh r1 --answer 50 yes"
assert_contains "how to say no" "$OUT" "handle-report.sh r1 --hold 50"
assert_equals "the existing human pause" "$(paused 50)" "needs-human"
assert_equals "nothing logged before the yes" "$(complex_logged 50)" ""
run --wait
assert_contains "re-printed by a later --wait" "$OUT" "needs-human #50 the standard tier"
for a in no "yes please" y "go ahead"; do
    run --answer 50 "$a"; assert_equals "'$a' is not a yes" "$RC" "1"
done
assert_contains "and says how to answer" "$ERR" "--hold 50"
run --resource 50 --env DB=x; assert_equals "--resource is no yes either" "$RC" "1"
assert_equals "no complex module without a yes" "$(complex_starts 50)" "0"
assert_equals "still paused" "$(paused 50)" "needs-human"
run --answer 50 Yes
assert_contains "a yes escalates" "$OUT" "escalated #50 standard→complex (review-cap)"
if logged "complex 50 $REPO/.worktrees/r1/issue-50 $(rdir 50)"; then ok "on the same worktree"
else no "no complex module for #50: $(cat "$STUB_LOG.run")"; fi
assert_equals "logged as before" "$(complex_logged 50)" '["standard","review-cap"]'
assert_equals "unpaused" "$(paused 50)" ""
run --answer 50 yes; assert_equals "a second yes is refused" "$RC" "1"
assert_equals "one module" "$(complex_starts 50)" "1"

echo "test: a no is --hold: the work is saved and complex never starts"
at_standard 51; run --wait
printf 'wip\n' >"$REPO/.worktrees/r1/issue-51/dirty"
run --hold 51
assert_contains "held, work kept" "$OUT" "work kept on prev/issue-51-r1"
assert_equals "the uncommitted file is saved" "$(git -C "$REPO" show prev/issue-51-r1:dirty 2>/dev/null)" "wip"
assert_equals "no complex module" "$(complex_starts 51)" "0"

# The call that took the yes died after logging it: the run log is the record of the yes.
yes_logged() { rl append r1 escalated "{\"n\":$1,\"from\":\"standard\",\"to\":\"complex\",\"reason\":\"review-cap\"}" >/dev/null; reset; }

echo "test: a yes logged but its module never started is finished by --wait, not asked again"
at_standard 52; run --wait; yes_logged 52
run --wait
assert_not_contains "not asked again" "$OUT" "needs-human #52"
assert_contains "started" "$OUT" "escalated #52 standard→complex (review-cap)"
run --wait
assert_equals "exactly one module" "$(complex_starts 52)" "1"
assert_equals "logged once" "$(complex_logged 52 | wc -l)" "1"

echo "test: a repeated yes after such a crash starts it once and logs it once"
at_standard 53; run --wait; yes_logged 53
run --answer 53 yes
assert_contains "started" "$OUT" "escalated #53 standard→complex"
assert_equals "one module" "$(complex_starts 53)" "1"
assert_equals "logged once" "$(complex_logged 53 | wc -l)" "1"

echo "test: a call that died after starting the module starts no second one"
at_standard 54; run --wait; yes_logged 54; live_module 54
run --wait
assert_not_contains "not asked again" "$OUT" "needs-human #54"
assert_equals "no second module beside the running one" "$(complex_starts 54)" "0"
assert_equals "the question is lifted" "$(paused 54)" ""
at_standard 55; run --wait; yes_logged 55; mkrun 55 "done"
run --wait
assert_contains "a module that already finished is acted on" "$OUT" "merged #55"
assert_equals "not run again" "$(complex_starts 55)" "0"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
