#!/usr/bin/env bash
#
# Tests for scripts/run-log.sh — the orchestrator's append-only run log.
#
# The log stores seven things and no more: scope, admitted, merged, held, released,
# escalated and integration-review. The vocabulary is small BY DESIGN — the issue
# thread carries everything else, and a second copy of a fact that lives on the issue
# can only disagree with it. So the tests pin the vocabulary shut as hard as they pin
# the folding.
#
# Covers:
#   * append -> replay round trip, in order, with a ts on every record
#   * append is APPEND-ONLY: a second writer never clobbers the first
#   * an unknown event, junk JSON, a non-object payload and a junk runid all fail
#   * state folds scope, held (deduped), merged, in_flight and escalation COUNTS
#   * a torn line is counted, never silently dropped
#   * replay/state on a run that was never logged fails loud
#   * the log is keyed per repo, beside the handoffs — two repos never collide
#
# Run: bash plugins/workflow/tests/test_run-log.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUNLOG="$PLUGIN_ROOT/scripts/run-log.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
GLOBAL_HOME="$WORK/home"
mkdir -p "$GLOBAL_HOME/.claude/handoffs"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in: $2)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

mkrepo() {
    mkdir -p "$1"
    git -C "$1" init -q
    git -C "$1" config user.email t@t.com
    git -C "$1" config user.name t
}
mkrepo "$WORK/repo"
mkrepo "$WORK/other"

# rl <repo> <args...>
rl() { local repo="$1"; shift; (cd "$repo" && HOME="$GLOBAL_HOME" bash "$RUNLOG" "$@") 2>"$WORK/err"; }
r()  { rl "$WORK/repo" "$@"; }
err() { cat "$WORK/err"; }

# rl() with HOME removed entirely rather than pointed somewhere fake.
rl_nohome() { local repo="$1"; shift; (cd "$repo" && env -u HOME bash "$RUNLOG" "$@") 2>"$WORK/err"; }

echo "test: no HOME at all -> fails where it can say why, not on an unbound variable"
# The per-repo keyed dir expands $HOME, and run-log.sh runs under `set -u`. That line sits
# BEFORE the runid and event validation, so any invocation inside a repo reaches it.
rl_nohome "$WORK/repo" append r1 scope '{"issues":[1]}'
case "$(err)" in
    *"unbound variable"*) no "no HOME: aborted on an unbound \$HOME" ;;
    *) ok "no HOME: no unbound-variable abort" ;;
esac

# ---------------------------------------------------------------------------
echo "test: append then replay round-trips, in order"
r append run1 scope '{"issues":[12,13,14]}'
r append run1 held '{"n":15,"why":"capped merge"}'
out=$(r replay run1)
assert_equals "two lines" "$(printf '%s\n' "$out" | wc -l)" "2"
assert_contains "scope first" "$(printf '%s\n' "$out" | head -1)" '"event": "scope"'
assert_contains "held second" "$(printf '%s\n' "$out" | tail -1)" '"event": "held"'
assert_contains "payload survives" "$out" "capped merge"
assert_contains "every record is timestamped" "$out" '"ts":'

echo "test: an event with no payload is fine"
r append run1 merged
assert_equals "three lines" "$(r replay run1 | wc -l)" "3"

echo "test: appending never clobbers — the log is append-only"
before=$(r replay run1 | wc -l)
r append run1 admitted '{"n":12}'
assert_equals "one more line, nothing lost" "$(r replay run1 | wc -l)" "$((before + 1))"

# ---------------------------------------------------------------------------
echo "test: state folds scope, held and escalation counts"
r append run2 scope '{"issues":[12,13]}'
r append run2 scope '{"issues":[13,14]}'
r append run2 held '{"n":15}'
r append run2 held '{"n":15}'
r append run2 escalated '{"n":12,"from":"trivial","to":"standard","reason":"review-cap"}'
r append run2 escalated '{"n":12,"from":"standard","to":"complex","reason":"stall"}'
r append run2 escalated '{"n":13,"from":"trivial","to":"standard","reason":"failed"}'
out=$(r state run2)
assert_contains "runid" "$out" "runid=run2"
assert_contains "scope is the union, in order" "$out" "scope=12,13,14"
assert_contains "held is deduped" "$out" "held=15"
assert_contains "escalation counts per issue" "$out" "escalated=12:2,13:1"
assert_contains "the escalation reason survives replay" "$(r replay run2)" '"reason": "review-cap"'
for gone in respawned= planned= consulted= followups= decision= follow-up=; do
    assert_not_contains "state has no $gone line" "$out" "$gone"
done

echo "test: integration-review is an accepted event (#121)"
r append run7 integration-review '{"high":1,"medium":0,"low":2,"child":900}'
assert_equals "append exits 0" "$?" "0"
assert_contains "replay shows the event" "$(r replay run7)" '"event": "integration-review"'

echo "test: admitted / merged fold into merged= and in_flight= (admitted - merged - held)"
r append run8 admitted '{"n":12,"tier":"standard"}'
r append run8 admitted '{"n":13,"tier":"trivial"}'
r append run8 admitted '{"n":14,"tier":"complex"}'
r append run8 merged '{"n":12,"sha":"abc1234"}'
r append run8 held '{"n":14,"why":"drained"}'
out=$(r state run8)
assert_contains "merged lists the merged issue" "$out" "merged=12"
assert_contains "in_flight is what is neither merged nor held" "$out" "in_flight=13"
r append run8 admitted '{"n":13,"tier":"trivial"}'
assert_contains "a repeated admission is not double-counted" "$(r state run8)" "in_flight=13"

echo "test: released lifts a hold and forgets the admission"
r append run9 admitted '{"n":20,"tier":"standard"}'
r append run9 held '{"n":20,"why":"failed: x"}'
r append run9 held '{"n":21,"why":"stale branch"}'
r append run9 released '{"n":20}'
out=$(r state run9)
assert_contains "only the other hold stays" "$out" "held=21"
assert_not_contains "20 is no longer in flight (it must be admitted afresh)" "$out" "in_flight=20"
r append run9 admitted '{"n":20,"tier":"standard"}'
assert_contains "a fresh admission after the release counts" "$(r state run9)" "in_flight=20"

echo "test: an empty log folds to empty fields, not a crash"
r append run3 merged
out=$(r state run3)
assert_contains "empty scope" "$out" "scope="
assert_contains "empty held" "$out" "held="
assert_contains "empty escalated" "$out" "escalated="
assert_contains "empty merged" "$out" "merged="
assert_contains "empty in_flight" "$out" "in_flight="

echo "test: a torn line is COUNTED, never silently dropped"
printf 'not json\n' >>"$(r path run2)"
assert_contains "reports the unparseable line" "$(r state run2)" "unparseable_lines=1"
assert_contains "and still folds the good ones" "$(r state run2)" "scope=12,13,14"

echo "test: an append after a torn (newline-less) last line is still recorded"
printf '{"torn' >>"$(r path run2)"
r append run2 held '{"n":77}' >/dev/null
assert_contains "the record after the torn line folds" "$(r state run2)" "held=15,77"
assert_equals "it is a line of its own" "$(tail -1 "$(r path run2)" | jq -r .n)" "77"

# ---------------------------------------------------------------------------
echo "test: the vocabulary is closed"
r append run1 spawned '{"n":12}' >/dev/null; assert_equals "unknown event exits 1" "$?" "1"
assert_contains "names the vocabulary" "$(err)" "scope | admitted | merged | held | released | escalated | integration-review"
for gone in planned consulted respawned decision follow-up; do
    r append run1 "$gone" '{"n":12}' >/dev/null; assert_equals "removed event $gone is refused" "$?" "1"
done
assert_not_contains "and did not write it" "$(r replay run1)" '"event": "spawned"' 
r append run1 >/dev/null; assert_equals "no event exits 1" "$?" "1"

echo "test: a payload cannot overwrite the fields the file guarantees"
r append run4 held '{"event":"spawned","ts":0,"n":9}'
line=$(r replay run4)
assert_contains "the event stays held" "$line" '"event": "held"'
assert_not_contains "the payload event is discarded" "$line" '"event": "spawned"'
assert_not_contains "the payload ts is discarded" "$line" '"ts": 0'
assert_contains "and it still folds as held" "$(r state run4)" "held=9"

echo "test: bad input fails loud"
r append run1 held 'not json' >/dev/null; assert_equals "junk payload exits 1" "$?" "1"
assert_contains "says it was not JSON" "$(err)" "not JSON"
r append run1 held '[1,2]' >/dev/null; assert_equals "a JSON array exits 1" "$?" "1"
assert_contains "wants an object" "$(err)" "must be a JSON object"
r append 'run 1;rm -rf' held >/dev/null; assert_equals "junk runid exits 1" "$?" "1"
r append '..' held >/dev/null; assert_equals "a .. runid exits 1 — dots are allowed, a path step is not" "$?" "1"
r bogus run1 >/dev/null; assert_equals "unknown command exits 1" "$?" "1"
r replay >/dev/null; assert_equals "missing runid exits 1" "$?" "1"

echo "test: a run that was never logged fails loud, not empty"
r replay never >/dev/null; assert_equals "replay exits 1" "$?" "1"
assert_contains "says where it looked" "$(err)" "no run log for 'never'"
r state never >/dev/null; assert_equals "state exits 1" "$?" "1"

# ---------------------------------------------------------------------------
echo "test: the log is keyed per repo, beside the handoffs"
assert_contains "lives under the keyed handoff dir" "$(r path run1)" "$GLOBAL_HOME/.claude/handoffs/"
assert_contains "in runs/" "$(r path run1)" "/runs/run1.jsonl"
rl "$WORK/other" append run1 scope '{"issues":[99]}'
assert_contains "another repo's run1 is a different file" \
    "$(rl "$WORK/other" state run1)" "scope=99"
assert_contains "and this repo's is untouched" "$(r state run1)" "scope=12,13,14"

echo "test: outside a git repo it fails loud rather than writing somewhere random"
(cd "$WORK" && HOME="$GLOBAL_HOME" bash "$RUNLOG" append run1 scope) >/dev/null 2>"$WORK/err"
assert_equals "exits 1" "$?" "1"
assert_contains "says why" "$(err)" "keyed per repo"

# ---------------------------------------------------------------------------
echo "test: keying still works with sha1sum absent from PATH (not present on macOS by default)"
NOSHA_BIN="$WORK/nosha-bin"
mkdir -p "$NOSHA_BIN"
for bin in git python3; do
    p="$(command -v "$bin" 2>/dev/null)" && ln -sf "$p" "$NOSHA_BIN/$bin"
done
BASH_BIN="$(command -v bash)"
nosha_dir="$(cd "$WORK/repo" && HOME="$GLOBAL_HOME" PATH="$NOSHA_BIN" "$BASH_BIN" "$RUNLOG" path run1 2>"$WORK/err")"
assert_equals "same keyed dir with sha1sum missing from PATH" "$nosha_dir" "$(r path run1)"

echo "test: run-log.sh does not depend on the sha1sum binary"
assert_not_contains "no sha1sum invocation in source" "$(cat "$RUNLOG")" "sha1sum"

echo "test: a failing key computation dies loud instead of collapsing to the unkeyed dir"
FAILPY_BIN="$WORK/failpy-bin"
mkdir -p "$FAILPY_BIN"
REAL_PYTHON3="$(command -v python3)"
REAL_GIT="$(command -v git)"
ln -sf "$REAL_GIT" "$FAILPY_BIN/git"
cat >"$FAILPY_BIN/python3" <<EOF
#!$BASH_BIN
if [ "\$1" = "-c" ]; then
    echo "simulated key-computation failure" >&2
    exit 1
fi
exec "$REAL_PYTHON3" "\$@"
EOF
chmod +x "$FAILPY_BIN/python3"
out=$(cd "$WORK/repo" && HOME="$GLOBAL_HOME" PATH="$FAILPY_BIN" "$BASH_BIN" "$RUNLOG" path run1 2>"$WORK/err")
rc=$?
assert_equals "exits 1 rather than printing a collapsed path" "$rc" "1"
assert_equals "prints nothing on stdout" "$out" ""
assert_contains "says the key computation failed" "$(cat "$WORK/err")" "key"

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
