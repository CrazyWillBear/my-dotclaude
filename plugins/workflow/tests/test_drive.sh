#!/usr/bin/env bash
#
# Tests for scripts/drive.sh — the /adhoc driver: handle-report.sh --wait until something needs the
# session, then end the run. The REAL drive.sh runs beside the real run-env.sh and run-log.sh;
# handle-report.sh and end-run.sh are stubs, each --wait running the next scripted step.
#
# Run: bash plugins/workflow/tests/test_drive.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_WF="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
WORK="$(mktemp -d)"
trap 'kill ${BG:-} 2>/dev/null; rm -rf "${WORK:?}"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs" STEPS="$WORK/steps" LOG="$WORK/log"
export CLAUDE_CODE_SESSION_ID=sess-a
unset CLAUDE_PROJECT_DIR ORCH_LOCKED ORCH_DEADLINE ORCH_INFRA
WF="$WORK/wf"; mkdir -p "$WF"
for f in drive.sh run-env.sh run-log.sh; do cp "$REAL_WF/$f" "$WF/"; done
cat >"$WF/handle-report.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$LOG.calls"
( : >&8 ) 2>/dev/null && echo "fd 8 leaked" >>"$LOG.fd8"
n="$(wc -l <"$LOG.calls")"
[ -f "$STEPS/$n" ] || { echo "error: the test scripted no step $n"; exit 9; }
. "$STEPS/$n"
STUB
cat >"$WF/end-run.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$LOG.end"
( : >&8 ) 2>/dev/null && echo "fd 8 leaked" >>"$LOG.fd8"
flock -n "$ORCH_RUN_ROOT/r1/.driver" true && echo free >>"$LOG.endlock" || echo held >>"$LOG.endlock"
echo "pr: https://example.test/pull/1"
exit "${STUB_END_RC:-0}"
STUB
REPO="$WORK/repo"; git init -q -b dev "$REPO"

rl() { (cd "$REPO" && bash "$WF/run-log.sh" "$@") >/dev/null; }
export -f rl; export WF REPO
# fresh — a launched run r1 and no steps
fresh() {
    rm -rf "${ORCH_RUN_ROOT:?}" "${STEPS:?}" "${HOME:?}" "$LOG".*
    mkdir -p "$ORCH_RUN_ROOT/r1" "$STEPS"
    printf 'RUNID=r1\nBASE_REPO=%s\n' "$REPO" >"$ORCH_RUN_ROOT/r1/run.env"
    echo sess-a >"$ORCH_RUN_ROOT/r1/owner"   # as launch.sh leaves it, with its `scope` event
    rl append r1 scope '{"issues":[7]}'
}
step() { printf '%s\n' "$2" >"$STEPS/$1"; }
drive() { OUT="$(cd "$REPO" && bash "$WF/drive.sh" r1 2>&1)"; RC=$?; }
calls() { cat "$LOG.calls" 2>/dev/null | grep -c .; }
ADMIT='rl append r1 admitted "{\"n\":7}"; echo "admitted #7 tier=trivial"; echo "in-flight: 7"'

echo "test: waits until the issue merges, then ends the run without the final review"
fresh
step 1 "$ADMIT"
step 2 'echo "waiting: 7 — call --wait again now"'
step 3 'rl append r1 merged "{\"n\":7,\"sha\":\"abc\"}"; echo "merged #7 abc"; echo "nothing-to-do: done"'
drive
assert_equals "exit 0" "$RC" "0"
assert_equals "three waits" "$(calls)" "3"
assert_equals "every one a --wait" "$(sort -u "$LOG.calls")" "r1 --wait"
assert_equals "end-run.sh, once" "$(cat "$LOG.end")" "r1 --adhoc"
assert_contains "what happened is shown" "$OUT" "merged #7"
assert_contains "and the PR line" "$OUT" "pr: https://example.test/pull/1"
assert_not_contains "the waiting chatter is not" "$OUT" "waiting:"
if [ -f "$ORCH_RUN_ROOT/r1/driven" ]; then ok "the run is marked driven"; else no "no driven marker"; fi
assert_equals "the driver lock is handed to neither the wait nor the end" "$(cat "$LOG.fd8" 2>/dev/null)" ""
assert_equals "the lock is held while the run is ended" "$(cat "$LOG.endlock")" "held"

for line in "needs-human #7 which one?" "conflict #7 post-fold — spawn workflow:merger" "unchecked #7 timed out" "merging #7 since 10:00"; do
    echo "test: '${line%% *}' stops the driver for the session to act"
    fresh
    step 1 "$ADMIT"
    step 2 "echo '$line'; echo 'in-flight: 7'"
    drive
    assert_equals "exit 0" "$RC" "0"
    assert_contains "the line is shown" "$OUT" "$line"
    assert_equals "no further wait" "$(calls)" "2"
    assert_equals "the run is not ended" "$(cat "$LOG.end" 2>/dev/null)" ""
    assert_equals "the run stays owned" "$(cat "$ORCH_RUN_ROOT/r1/owner" 2>/dev/null)" "sess-a"
done

echo "test: a held issue stops the driver and hands the choice to the user"
fresh
echo sess-a >"$ORCH_RUN_ROOT/r1/owner"
step 1 "$ADMIT"
step 2 'rl append r1 held "{\"n\":7,\"why\":\"failed: x\"}"; echo "held #7 failed: x"; echo "nothing-to-do: x"'
drive
assert_equals "exit 0" "$RC" "0"
assert_contains "why" "$OUT" "held #7 failed: x"
assert_contains "how to retry" "$OUT" "--retry 7"
assert_contains "how to give up" "$OUT" "end-run.sh\" r1 --adhoc"
assert_equals "the run is not ended" "$(cat "$LOG.end" 2>/dev/null)" ""
assert_equals "still owned: a --retry must be seen by the Stop hook" "$(cat "$ORCH_RUN_ROOT/r1/owner" 2>/dev/null)" "sess-a"

echo "test: nothing admissible (an e2e-gate hold) stops it"
fresh
echo sess-a >"$ORCH_RUN_ROOT/r1/owner"
step 1 'echo "nothing-to-do: e2e-gate held by open mock-debt"'
drive
assert_equals "exit 0" "$RC" "0"
assert_equals "one wait" "$(calls)" "1"
assert_equals "no end" "$(cat "$LOG.end" 2>/dev/null)" ""

echo "test: an error line or a failing wait is a failure, not a loop"
fresh; step 1 'echo "error: no scoped issue is READY"'; drive
assert_equals "an error: line with exit 0 still fails" "$RC" "1"
assert_contains "shown" "$OUT" "error: no scoped issue is READY"
fresh; step 1 'echo "error: cannot read the run log" >&2; exit 1'; drive
assert_equals "exit 1" "$RC" "1"
assert_contains "shown" "$OUT" "cannot read the run log"
assert_equals "one wait" "$(calls)" "1"

echo "test: with nothing in flight yet, a deferred pick or a busy run is waited out"
fresh
step 1 'echo "waiting: another admit.sh or handle-report.sh is still running on run r1"'
step 2 ': >"$ORCH_RUN_ROOT/r1/deferred"; echo "deferred #7 no time left"'
step 3 'rm "$ORCH_RUN_ROOT/r1/deferred"; rl append r1 merged "{\"n\":7,\"sha\":\"abc\"}"; echo "merged #7 abc"'
drive
assert_equals "exit 0" "$RC" "0"
assert_equals "kept waiting" "$(calls)" "3"
assert_equals "then ended" "$(cat "$LOG.end")" "r1 --adhoc"

echo "test: a failing end-run.sh is reported as a failure"
fresh
step 1 'rl append r1 merged "{\"n\":7,\"sha\":\"abc\"}"; echo "merged #7 abc"'
STUB_END_RC=1 drive
assert_equals "exit 1" "$RC" "1"

echo "test: one driver per run; its lock dies with it, not with what it started"
fresh
step 1 'sleep 3; echo "needs-human #7 q"'
(cd "$REPO" && exec bash "$WF/drive.sh" r1 >/dev/null 2>&1) & BG=$!
for _ in $(seq 1 50); do [ -s "$LOG.calls" ] && break; sleep 0.1; done
drive
assert_equals "a second driver is refused" "$RC" "1"
assert_contains "and says why" "$OUT" "already has a driver"
assert_equals "without waiting" "$(calls)" "1"
wait "$BG"
fresh
step 1 'sleep 30 >/dev/null 2>&1 & echo "needs-human #7 q"'
drive
if flock -n "$ORCH_RUN_ROOT/r1/.driver" true; then ok "the lock is free once the driver exits"; else no "a child kept the driver lock"; fi

echo "test: a paused issue with no readable line stops the driver instead of spinning"
fresh
step 1 "$ADMIT"
step 2 'echo "paused: #7 (needs-human)"; echo "in-flight: 7"'
drive
assert_equals "exit 0" "$RC" "0"
assert_equals "no further wait" "$(calls)" "2"
fresh
step 1 "$ADMIT"
step 2 'echo "paused: no new work while #7 post-fold check has not passed"; echo "in-flight: 7"'
step 3 'rl append r1 merged "{\"n\":7,\"sha\":\"abc\"}"; echo "merged #7 abc"'
drive
assert_equals "a running check is not a stop" "$(calls)" "3"

echo "test: a killed driver's lock is free even while its wait runs on"
fresh
step 1 'sleep 3; echo "needs-human #7 q"'
(cd "$REPO" && exec bash "$WF/drive.sh" r1 >/dev/null 2>&1) & BG=$!
for _ in $(seq 1 50); do [ -s "$LOG.calls" ] && break; sleep 0.1; done
kill -9 "$BG"; wait "$BG" 2>/dev/null
if flock -n "$ORCH_RUN_ROOT/r1/.driver" true; then ok "lock free"; else no "the orphaned wait keeps the lock"; fi
sleep 3

echo "test: the run's worktree is locked, so the session-start cleanup cannot take it"
fresh
git -C "$REPO" -c user.email=t@t.t -c user.name=t commit -q --allow-empty -m init
git -C "$REPO" worktree add -q -b orchestrate-r1 "$WORK/runwt"
printf 'ORCH_WT=%s\n' "$WORK/runwt" >>"$ORCH_RUN_ROOT/r1/run.env"
step 1 'echo "needs-human #7 q"'
drive
assert_contains "locked" "$(git -C "$REPO" worktree list --porcelain)" "locked"
if git -C "$REPO" worktree remove "$WORK/runwt" >/dev/null 2>&1; then no "a plain remove took it"; else ok "a plain remove is refused"; fi

echo "test: a driver started on an ended run reports its PR and does not touch it"
fresh
rm "$ORCH_RUN_ROOT/r1/owner"
printf 'pr: https://example.test/pull/3\n' >"$ORCH_RUN_ROOT/r1/ended"
drive
assert_equals "exit 0" "$RC" "0"
assert_contains "the PR" "$OUT" "pr: https://example.test/pull/3"
assert_equals "no wait, no second end" "$(calls)$(cat "$LOG.end" 2>/dev/null)" "0"
assert_equals "not claimed again" "$(cat "$ORCH_RUN_ROOT/r1/owner" 2>/dev/null)" ""
# the run ends while this driver is waiting (an orphaned end-run.sh finishing)
fresh
step 1 "$ADMIT"
step 2 'printf "pr: https://example.test/pull/4\n" >"$ORCH_RUN_ROOT/r1/ended"; rl append r1 merged "{\"n\":7,\"sha\":\"abc\"}"; echo "merged #7 abc"'
drive
assert_contains "reported" "$OUT" "pr: https://example.test/pull/4"
assert_equals "not ended twice" "$(cat "$LOG.end" 2>/dev/null)" ""

echo "test: the lines the driver stops on are the ones the scripts print"
SCRIPTS="$(cat "$REAL_WF/handle-report.sh" "$REAL_WF/admit.sh" "$REAL_WF/run-env.sh")"
for p in '"needs-human #$n ' '"conflict #$n ' '"unchecked #$1 ' '"merging #$1 ' 'echo "paused: ${PAUSED' 'echo "paused: no new work' 'echo "waiting: ' 'echo "error: $*"'; do
    assert_contains "$p" "$SCRIPTS" "$p"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
