#!/usr/bin/env bash
#
# Tests for scripts/stop-guard.sh — the Stop hook that keeps an /orchestrate session from ending
# its turn while only that session can move the run on.
#
# The REAL hook runs beside the real run-env.sh and run-log.sh against a fake run root and a real
# git repo (the run log is keyed per repo). It is driven through the command in hooks/hooks.json,
# as Claude Code runs it.
#
# Run: bash plugins/workflow/tests/test_stop-guard.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs"
unset CLAUDE_PROJECT_DIR ORCH_LOCKED ORCH_DEADLINE ORCH_INFRA
REPO="$WORK/repo"
git init -q -b dev "$REPO"

CMD="$(jq -r '.hooks.Stop[0].hooks[0].command' "$PLUGIN_ROOT/hooks/hooks.json")"

# mkrun <runid> <owner session> <in-flight issue…>
mkrun() {
    local r="$1" owner="$2" n; shift 2
    mkdir -p "$ORCH_RUN_ROOT/$r"
    printf 'RUNID=%s\nBASE_REPO=%s\n' "$r" "$REPO" >"$ORCH_RUN_ROOT/$r/run.env"
    printf '%s\n' "$owner" >"$ORCH_RUN_ROOT/$r/owner"
    for n in "$@"; do mkdir -p "$ORCH_RUN_ROOT/$r/issue-$n"; rl append "$r" admitted "{\"n\":$n}"; done
}
rl() { (cd "$REPO" && bash "$PLUGIN_ROOT/scripts/run-log.sh" "$@"); }
paused() { printf '%s\n' "${@:3}" >"$ORCH_RUN_ROOT/$1/issue-$2/paused"; }   # <runid> <N> <line…>
reset() { rm -rf "${ORCH_RUN_ROOT:?}" "${HOME:?}"; }
# stop <session> [plugin root] [extra json] — run the hook as Claude Code does.
stop() {
    local extra="${3:-}"; [ -n "$extra" ] || extra='{}'
    OUT="$(cd "$REPO" && jq -cn --arg s "$1" --argjson e "$extra" '{session_id: $s, hook_event_name: "Stop", stop_hook_active: false} + $e' \
        | CLAUDE_PLUGIN_ROOT="${2:-$PLUGIN_ROOT}" sh -c "$CMD" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
}
may_end() { assert_equals "$1: exit 0" "$RC" "0"; assert_equals "$1: no output" "$OUT$ERR" ""; }
reason() { jq -r 'select(.decision == "block") | .reason' <<<"$OUT" 2>/dev/null; }

echo "test: no run at all — the turn ends"
reset
stop s1
may_end "no run root"

echo "test: a module in flight blocks the turn, with the exact --wait command"
reset; mkrun r1 s1 452
stop s1
assert_equals "exit 0" "$RC" "0"
assert_contains "the command" "$(reason)" "bash \"$PLUGIN_ROOT/scripts/handle-report.sh\" r1 --wait"
assert_contains "names the issue" "$(reason)" "#452"
assert_contains "says nothing will wake it" "$(reason)" "Nothing wakes you"
assert_not_contains "offers no way out of waiting" "$(reason)" "--detach"
stop s1 "$PLUGIN_ROOT" '{"stop_hook_active": true}'
assert_contains "still blocks on a repeat: one worker can need many waits" "$(reason)" "r1 --wait"

echo "test: another session in the same repo is never blocked"
stop s2
may_end "other session"

echo "test: every in-flight issue waiting on a person — the turn ends"
reset; mkrun r1 s1 11 12
paused r1 11 needs-human "needs-human #11 which?"
paused r1 12 needs-human "needs-human #12 why?"
stop s1
may_end "all on a human"

echo "test: one waiting on a person, one still running — blocked on the running one only"
reset; mkrun r1 s1 11 12
paused r1 11 needs-human "needs-human #11 which?"
stop s1
assert_contains "blocked on #12" "$(reason)" "#12"
assert_not_contains "not on #11" "$(reason)" "#11"

echo "test: a conflict no merger is running for blocks, claimed or not"
reset; mkrun r1 s1 11
paused r1 11 conflict "conflict #11 f"
stop s1
assert_contains "unclaimed conflict" "$(reason)" "r1 --wait"
paused r1 11 post-fold "conflict #11 post-fold"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": []}'
assert_contains "unclaimed post-fold fix" "$(reason)" "r1 --wait"
paused r1 11 conflict "conflict #11 f" "merging 1798000000"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": []}'
assert_contains "claimed, its merger gone" "$(reason)" "r1 --wait"

echo "test: a merger running in the background — no --wait beside it, so the turn ends"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": [{"type": "subagent", "agent_type": "workflow:merger", "status": "running"}]}'
may_end "merger running"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": [{"type": "subagent", "agent_type": "Explore"}, {"type": "shell", "command": "merger"}]}'
assert_contains "no other background task counts" "$(reason)" "r1 --wait"

echo "test: a fold queued behind a merger that is gone blocks: --wait has it to land"
reset; mkrun r1 s1 12
paused r1 12 fold-queued "queued #12 behind #11"
stop s1
assert_contains "stranded" "$(reason)" "#12"

echo "test: a deferred pick not yet retried blocks, with nothing else to wait on"
reset; mkrun r1 s1 11
paused r1 11 needs-human "needs-human #11 which?"
: >"$ORCH_RUN_ROOT/r1/deferred"
stop s1
assert_contains "blocked" "$(reason)" "deferred pick"
assert_contains "with the command that retries it" "$(reason)" "r1 --wait"
rm "$ORCH_RUN_ROOT/r1/deferred"
stop s1
may_end "retried"

echo "test: nothing in flight — the turn ends"
reset; mkrun r1 s1 11 12
rl append r1 merged '{"n":11}'; rl append r1 held '{"n":12}'
stop s1
may_end "nothing in flight"

echo "test: an ended or detached run (no owner) — the turn ends"
reset; mkrun r1 s1 11
rm "$ORCH_RUN_ROOT/r1/owner"
stop s1
may_end "no owner"

echo "test: two runs of one session — the one with work blocks"
reset; mkrun r1 s1; mkrun r2 s1 12
stop s1
assert_contains "names r2" "$(reason)" "r2 --wait"

echo "test: the hook fails — the turn ends and it says so"
reset; mkrun r1 s1 11
rm "$ORCH_RUN_ROOT/r1/run.env"
stop s1
assert_equals "exit 1: a non-blocking error" "$RC" "1"
assert_equals "no decision" "$OUT" ""
assert_contains "says so" "$ERR" "stop-guard"
mkdir -p "$WORK/broken/scripts"; printf 'if then\n' >"$WORK/broken/scripts/stop-guard.sh"
stop s1 "$WORK/broken"
assert_equals "a script that does not even parse (bash exits 2) never blocks" "$RC" "1"
assert_contains "says so" "$ERR" "stop-guard"

echo "test: a broken run does not hide a healthy one"
reset; mkrun r1 s1 11; mkrun r2 s1 12
rm "$ORCH_RUN_ROOT/r1/run.env"
stop s1
assert_contains "r2 still blocks" "$(reason)" "r2 --wait"

echo "test: a driven (/adhoc) run — a live driver holds it, so the turn ends"
reset; mkrun r1 s1 11; : >"$ORCH_RUN_ROOT/r1/driven"
exec 7>"$ORCH_RUN_ROOT/r1/.driver"; flock 7
stop s1
may_end "driver alive"
mine="{\"background_tasks\": [{\"type\": \"shell\", \"command\": \"bash \\\"$PLUGIN_ROOT/scripts/drive.sh\\\" r1\"}]}"
stop s1 "$PLUGIN_ROOT" "$mine"
may_end "driver alive and this session's own"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": []}'
assert_contains "a driver that is not this session's wakes nobody" "$(reason)" "pkill -f 'drive[.]sh r1'"
stop s1 "$PLUGIN_ROOT" '{"background_tasks": [{"type": "shell", "command": "bash drive.sh r9"}]}'
assert_contains "another run's driver is not this one's" "$(reason)" "r1"
exec 7>&-

echo "test: a driven run whose driver died with work left — restart the driver, in the background"
stop s1
assert_contains "the driver command" "$(reason)" "bash \"$PLUGIN_ROOT/scripts/drive.sh\" r1"
assert_contains "in the background" "$(reason)" "run_in_background"
assert_not_contains "never a foreground --wait" "$(reason)" "r1 --wait"
paused r1 11 needs-human "needs-human #11 which?"
stop s1
may_end "driven, waiting on a person"

echo "test: a driven run that merged but was never ended (its driver died first) blocks"
reset; mkrun r1 s1 11; : >"$ORCH_RUN_ROOT/r1/driven"; rl append r1 merged '{"n":11}'
stop s1
assert_contains "restart the driver" "$(reason)" "drive.sh\" r1"
assert_contains "names what is left" "$(reason)" "not yet pushed"

echo "test: a driven run with only a held issue waits on the user"
reset; mkrun r1 s1 11; : >"$ORCH_RUN_ROOT/r1/driven"; rl append r1 held '{"n":11}'
stop s1
may_end "driven, held"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
