#!/usr/bin/env bash
#
# Tests for scripts/follow-up.sh --integration — the end-of-run review of the folded range
# files one high/medium follow-up issue. Only `gh` and `claude` are stubbed; review-cmd.sh,
# review-counts.sh and run-log.sh are the real ones.
#
# Run: bash plugins/workflow/tests/test_follow-up.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FOLLOWUP="$PLUGIN_ROOT/scripts/follow-up.sh"
RUNLOG="$PLUGIN_ROOT/scripts/run-log.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in: $2)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3' in: $2)" ;; *) ok "$1" ;; esac; }

OLD_CYCLE_FLAG='--max'"-cycles"
assert_not_contains "the removed cycle flag is absent from the follow-up contract" "$(cat "$FOLLOWUP")" "$OLD_CYCLE_FLAG"

export HOME="$WORK/home"; mkdir -p "$HOME"
git init -q "$WORK/repo" && cd "$WORK/repo" || exit 1
export ORCH_RUN_ROOT="$WORK/runs"
export ORCH_INFRA="$PLUGIN_ROOT/../infra/scripts"
BIN="$WORK/bin"; mkdir -p "$BIN"
cat >"$BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"${STUB_GH_ARGV:-/dev/null}"
if [ "${1:-}" = issue ] && [ "${2:-}" = view ]; then
    [ -z "${STUB_GH_PRD:-}" ] || { [ "$3" = 7 ] || exit 1; printf '%s' "$STUB_GH_PRD"; exit 0; }
    [ -n "${STUB_GH_COMMENTS:-}" ] || STUB_GH_COMMENTS='{"comments":[]}'
    printf '%s' "$STUB_GH_COMMENTS"
    exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = create ]; then
    while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "${STUB_GH_BODY:-/dev/null}"; shift; done
    echo "https://github.com/o/r/issues/${STUB_GH_NEW:-131}"
fi
exit 0
STUB
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"
export STUB_GH_ARGV="$WORK/gh-argv" STUB_GH_BODY="$WORK/body"

reset() { rm -f "$WORK/gh-argv" "$WORK/body"; }
run_from() { local repo="$1"; shift; OUT="$(cd "$repo" && bash "$FOLLOWUP" "$@" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"; }
creates() { cat "$WORK/gh-argv" 2>/dev/null | grep -c '^create$'; }

# ---------------------------------------------------------------------------
echo "test: end-of-run integration review runs on the detached merged head"
INTEGRATION_REPO="$WORK/integration-repo"
mkdir -p "$INTEGRATION_REPO"
git -C "$INTEGRATION_REPO" init -q
git -C "$INTEGRATION_REPO" config user.email t@t.com
git -C "$INTEGRATION_REPO" config user.name t
printf 'base\n' >"$INTEGRATION_REPO/base.txt"
git -C "$INTEGRATION_REPO" add base.txt
git -C "$INTEGRATION_REPO" commit -qm base
INTEGRATION_BASE="$(git -C "$INTEGRATION_REPO" rev-parse HEAD)"
git -C "$INTEGRATION_REPO" checkout -qb issue-1
printf 'slice one\n' >"$INTEGRATION_REPO/one.txt"
git -C "$INTEGRATION_REPO" add one.txt
git -C "$INTEGRATION_REPO" commit -qm 'issue 1'
git -C "$INTEGRATION_REPO" checkout -qb issue-2 "$INTEGRATION_BASE"
printf 'slice two\n' >"$INTEGRATION_REPO/two.txt"
git -C "$INTEGRATION_REPO" add two.txt
git -C "$INTEGRATION_REPO" commit -qm 'issue 2'
git -C "$INTEGRATION_REPO" checkout -qb run "$INTEGRATION_BASE"
git -C "$INTEGRATION_REPO" merge -q --no-ff issue-1 -m 'merge issue 1'
git -C "$INTEGRATION_REPO" merge -q --no-ff issue-2 -m 'merge issue 2'
INTEGRATION_HEAD="$(git -C "$INTEGRATION_REPO" rev-parse HEAD)"
INTEGRATION_GRAPH="$WORK/integration-graph.json"
cat >"$INTEGRATION_GRAPH" <<'JSON'
{"issues":[{"n":1,"tier":"standard"},{"n":2,"tier":"complex"}]}
JSON
export CLAUDE_LOG="$WORK/claude.log"
cat >"$BIN/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\nPWD=%s\nHEAD=%s\n' "$*" "$PWD" "$(git rev-parse HEAD)" >>"$CLAUDE_LOG"
printf '%s' "${CLAUDE_REVIEW_OUT:-}"
STUB
chmod +x "$BIN/claude"

echo "test: P1 and P3 findings file one highest-tier follow-up and log counts"
reset
export STUB_GH_NEW=900 CLAUDE_REVIEW_OUT=$'- [P1] shared contract broke — one.txt:1\n- [P3] wording nit — two.txt:1'
cp "$INTEGRATION_GRAPH" "$WORK/integration-before.json"
run_from "$INTEGRATION_REPO" --integration int_findings "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "exits 0" "$RC" "0"
assert_equals "exactly one gh issue create" "$(creates)" "1"
ARGV="$(cat "$WORK/gh-argv")"
BODY="$(cat "$WORK/body")"
assert_contains "body has the P1 verbatim" "$BODY" "- [P1] shared contract broke — one.txt:1"
assert_not_contains "body omits the P3" "$BODY" "wording nit"
assert_contains "labels highest tier complex" "$ARGV" "tier:complex"
assert_contains "labels ready-for-agent" "$ARGV" "ready-for-agent"
assert_contains "a complex graph reviews on opus high" "$(cat "$WORK/claude.log")" "--model opus --effort high"
assert_not_contains "review cwd is outside the source repo" "$(cat "$WORK/claude.log")" "PWD=$INTEGRATION_REPO"
assert_contains "review checkout is at the frozen head" "$(cat "$WORK/claude.log")" "HEAD=$INTEGRATION_HEAD"
REPLAY="$(cd "$INTEGRATION_REPO" && HOME="$HOME" bash "$RUNLOG" replay int_findings)"
assert_contains "logs high count" "$REPLAY" '"high": 1'
assert_contains "logs medium count" "$REPLAY" '"medium": 0'
assert_contains "logs low count" "$REPLAY" '"low": 1'
assert_contains "logs the filed child" "$REPLAY" '"child": 900'
assert_contains "prints the integration counts" "$OUT" "integration-review: 1 high, 0 medium, 1 low"
cmp -s "$INTEGRATION_GRAPH" "$WORK/integration-before.json" && ok "graph byte-identical" || no "graph byte-identical"

echo "test: a clean integration review files nothing and logs null child"
reset
export CLAUDE_REVIEW_OUT='No findings.'
run_from "$INTEGRATION_REPO" --integration int_clean "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "clean review exits 0" "$RC" "0"
assert_equals "clean review creates nothing" "$(creates)" "0"
assert_contains "clean review logs zero counts" "$(cd "$INTEGRATION_REPO" && bash "$RUNLOG" replay int_clean)" '"high": 0, "low": 0, "medium": 0'
assert_contains "clean review logs null child" "$(cd "$INTEGRATION_REPO" && bash "$RUNLOG" replay int_clean)" '"child": null'
assert_contains "clean review says nothing filed" "$OUT" "nothing filed"

echo "test: a bare No findings. on a big range is flagged UNVERIFIED, not clean"
reset
export CLAUDE_REVIEW_OUT='No findings.'
INTEGRATION_MIN_FILES=1 run_from "$INTEGRATION_REPO" --integration int_bare "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "still exits 0" "$RC" "0"
assert_contains "flags the bare verdict" "$OUT" "UNVERIFIED"
assert_contains "keeps the zero counts" "$OUT" "0 high, 0 medium, 0 low"
run_from "$INTEGRATION_REPO" --integration int_bare2 "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_not_contains "a small range stays unflagged" "$OUT" "UNVERIFIED"

echo "test: a graph topping out below complex reviews on sonnet xhigh"
reset
: >"$CLAUDE_LOG"
STD_GRAPH="$WORK/std-graph.json"
printf '{"issues":[{"n":1,"tier":"trivial"},{"n":2,"tier":"standard"}]}' >"$STD_GRAPH"
run_from "$INTEGRATION_REPO" --integration int_std "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$STD_GRAPH"
assert_equals "standard graph exits 0" "$RC" "0"
assert_contains "a standard graph reviews on sonnet xhigh" "$(cat "$CLAUDE_LOG")" "--model sonnet --effort xhigh"

echo "test: an unparseable integration review fails without a child or event"
reset
export CLAUDE_REVIEW_OUT='Looks fine to me.'
run_from "$INTEGRATION_REPO" --integration int_bad "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "unparseable review exits non-zero" "$RC" "1"
assert_equals "unparseable review creates nothing" "$(creates)" "0"
(cd "$INTEGRATION_REPO" && bash "$RUNLOG" replay int_bad >/dev/null 2>&1); replay_rc=$?
assert_equals "unparseable review logs no event" "$replay_rc" "1"
assert_equals "unparseable review output is kept in the run dir" \
    "$(cat "$ORCH_RUN_ROOT/int_bad/integration-review.txt" 2>/dev/null)" "Looks fine to me."
assert_contains "the failure names the kept review" "$ERR" "$ORCH_RUN_ROOT/int_bad/integration-review.txt"

echo "test: the reviewer is told to wrap up at the soft limit and stopped at the hard one"
reset
export CLAUDE_REVIEW_OUT='No findings.'
cp "$BIN/claude" "$WORK/claude.plain"
# Runs the hook it was handed after each of two "tool calls", as claude would.
cat >"$BIN/claude" <<'STUB'
#!/usr/bin/env bash
[ "$2" = --settings ] || exit 9
cmd="$(jq -r '.hooks.PostToolUse[0].hooks[0].command' <<<"$3")"
for _ in 1 2; do echo '{}' | bash -c "$cmd" >>"$CLAUDE_LOG.hook"; done
sleep "${STUB_SLEEP:-0}"
printf '%s' "$CLAUDE_REVIEW_OUT"
STUB
run_from "$INTEGRATION_REPO" --integration int_early "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "an early review succeeds" "$RC" "0"
assert_not_contains "and is not marked as cut short" "$OUT" "CUT SHORT"
assert_equals "and is told nothing" "$(cat "$CLAUDE_LOG.hook")" ""
INTEGRATION_WRAPUP=0 run_from "$INTEGRATION_REPO" --integration int_late "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
assert_equals "a late one succeeds too" "$RC" "0"
assert_equals "told once, not per tool call" "$(jq -r '.hookSpecificOutput.hookEventName' "$CLAUDE_LOG.hook")" "PostToolUse"
assert_contains "and its result is marked as cut short" "$OUT" "CUT SHORT"
assert_contains "to wrap up" "$(cat "$CLAUDE_LOG.hook")" "Wrap up soon: this review is stopped, and lost, in about 14 minutes"
export STUB_SLEEP=20
INTEGRATION_TIMEOUT=1 run_from "$INTEGRATION_REPO" --integration int_hard "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH"
unset STUB_SLEEP
assert_equals "the hard limit fails the review" "$RC" "1"
assert_contains "and says why" "$ERR" "stopped after 1 s without a verdict"
mv "$WORK/claude.plain" "$BIN/claude"

echo "test: the reviewer gets the PRD and the merged issues to check the code against"
reset
export CLAUDE_REVIEW_OUT='No findings.' STUB_GH_PRD='{"title":"PRD-TITLE","body":"PRD-BODY"}'
cp "$BIN/claude" "$WORK/claude.plain"
printf '#!/usr/bin/env bash\ncat >"$CLAUDE_LOG.prompt"\nprintf %%s "$CLAUDE_REVIEW_OUT"\n' >"$BIN/claude"
cat >"$WORK/bodies.json" <<'JSON'
{"issues":[{"n":1,"tier":"standard","title":"ONE","body":"Part of #7\n\nBODY-ONE"},{"n":2,"tier":"standard","title":"TWO","body":"Part of #7\n\nBODY-TWO"},{"n":12,"tier":"standard","title":"TWELVE","body":"BODY-UNMERGED"}]}
JSON
for n in 1 2; do (cd "$INTEGRATION_REPO" && bash "$RUNLOG" append int_ctx merged "{\"n\":$n,\"sha\":\"$INTEGRATION_HEAD\"}" >/dev/null); done
run_from "$INTEGRATION_REPO" --integration int_ctx "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$WORK/bodies.json"
P="$(cat "$CLAUDE_LOG.prompt")"
assert_equals "exits 0" "$RC" "0"
assert_equals "says nothing went wrong" "$ERR" ""
assert_equals "the PRD, once" "$(grep -c 'PRD-BODY' <<<"$P")" "1"
assert_contains "a merged issue" "$P" "BODY-ONE"
assert_contains "the other merged issue" "$P" "BODY-TWO"
assert_not_contains "never one that did not merge" "$P" "BODY-UNMERGED"
assert_contains "told to check against them" "$P" "a requirement or decision it breaks or"
STUB_GH_PRD='{}' ; sed 's/#7/#8/' "$WORK/bodies.json" >"$WORK/bad-prd.json"
run_from "$INTEGRATION_REPO" --integration int_ctx "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$WORK/bad-prd.json"
assert_equals "an unreadable PRD still reviews" "$RC" "0"
assert_contains "and says it had no context" "$ERR" "checked the code without them"
assert_not_contains "with no half-built context" "$(cat "$CLAUDE_LOG.prompt")" "BODY-ONE"
mv "$WORK/claude.plain" "$BIN/claude"; unset STUB_GH_PRD

echo "test: integration mode refuses a graph without tiered issues and bad arg counts"
NO_TIER_GRAPH="$WORK/no-tier.json"
printf '{"issues":[{"n":1,"tier":null}]}' >"$NO_TIER_GRAPH"
run_from "$INTEGRATION_REPO" --integration int_no_tier "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$NO_TIER_GRAPH"
assert_equals "no tier exits non-zero" "$RC" "1"
run_from "$INTEGRATION_REPO" --integration int_bad_args "$INTEGRATION_BASE" "$INTEGRATION_HEAD"
assert_equals "bad arg count exits non-zero" "$RC" "1"
unset STUB_GH_NEW CLAUDE_REVIEW_OUT

echo "test: the cap mode is gone — only --integration is accepted"
run_from "$INTEGRATION_REPO" r1 84 complex "$INTEGRATION_GRAPH"
assert_equals "the old cap form exits 1" "$RC" "1"
assert_contains "and prints the integration usage" "$ERR" "usage: follow-up.sh --integration"

echo "test: with no ORCH_RUN_ROOT the review is kept under the same run root as run-env.sh"
reset
export CLAUDE_REVIEW_OUT='Looks fine to me.'
OUT="$(cd "$INTEGRATION_REPO" && env -u ORCH_RUN_ROOT bash "$FOLLOWUP" --integration int_default "$INTEGRATION_BASE" "$INTEGRATION_HEAD" "$INTEGRATION_GRAPH" 2>&1)"
assert_equals "kept at ~/.claude/orchestrate-runs" "$(cat "$HOME/.claude/orchestrate-runs/int_default/integration-review.txt" 2>/dev/null)" "Looks fine to me."
unset CLAUDE_REVIEW_OUT

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
