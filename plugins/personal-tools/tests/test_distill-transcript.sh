#!/usr/bin/env bash
#
# Tests for scripts/distill-transcript.sh — the session-log distiller /verify-plan
# runs before it measures.
#
# A Claude Code transcript is mostly NOT conversation: tool results, tool-call
# parameters, thinking blocks and harness bookkeeping dwarf the spoken text. On a
# real design session this measured 1.71 MB raw against ~138 KB of actual dialogue.
# Distilling first is what keeps a long session under /verify-plan's size cap
# instead of tripping it — and a long design session is exactly when you most want
# the check to run.
#
# The contract that matters: EVERY non-blank user/assistant text block survives.
# Losing one silently would make the verifier report ALIGNED against a decision it
# never read, which is worse than not running it at all.
#
# Covers:
#   * every non-blank text block is kept, in order, labelled by role
#   * bare-string content (user turns) and text blocks (assistant turns) both kept
#   * tool_use / tool_result / thinking blocks are dropped, except AskUserQuestion's
#     questions and answers (decisions are made there)
#   * non-user/assistant entries (system, attachment, ...) are dropped
#   * a turn whose only content is a tool_result produces no stanza
#   * malformed JSON lines are skipped, not fatal
#   * output is substantially smaller than input
#   * usage / missing-file errors exit non-zero
#
# Run: bash plugins/personal-tools/tests/test_distill-transcript.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DISTILL="$PLUGIN_ROOT/scripts/distill-transcript.sh"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail+1)); printf '  FAIL: %s\n' "$1"; }
assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing: $3)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected: $3)" ;; *) ok "$1" ;; esac; }
assert_equals()       { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }

SRC="$WORK/t.jsonl"
{
  # user turn, bare-string content
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"USERSAIDONE"}}'
  # assistant turn: thinking + text + tool_use — only the text survives
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"THINKINGSECRET"},{"type":"text","text":"ASSISTANTSAIDONE"},{"type":"tool_use","name":"Bash","input":{"command":"TOOLCALLJUNK"}}]}}'
  # user turn that is ONLY a tool_result — no stanza
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"TOOLRESULTJUNK"}]}}'
  # user turn: tool_result AND text — the text survives
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"MOREJUNK"},{"type":"text","text":"USERSAIDTWO"}]}}'
  # harness bookkeeping entries — dropped wholesale
  printf '%s\n' '{"type":"system","content":"SYSTEMJUNK"}'
  printf '%s\n' '{"type":"attachment","content":"ATTACHJUNK"}'
  # blank text block — produces no stanza
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"   "}]}}'
  # malformed line — skipped, not fatal
  printf '%s\n' '{"type":"assistant","message":{'
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ASSISTANTSAIDTWO"}]}}'
} > "$SRC"

OUT="$WORK/out.md"
run_out="$(bash "$DISTILL" "$SRC" "$OUT" 2>&1)"; rc=$?
assert_equals "exits 0 on a valid transcript" "$rc" "0"
body="$(cat "$OUT" 2>/dev/null || true)"

echo "test: every spoken turn survives"
assert_contains "user bare-string kept"          "$body" "USERSAIDONE"
assert_contains "assistant text kept"            "$body" "ASSISTANTSAIDONE"
assert_contains "user text beside a tool_result" "$body" "USERSAIDTWO"
assert_contains "turn after a malformed line"    "$body" "ASSISTANTSAIDTWO"
assert_contains "roles are labelled"             "$body" "=== USER ==="
assert_contains "assistant role labelled"        "$body" "=== ASSISTANT ==="

echo "test: non-conversation content is dropped"
assert_not_contains "thinking dropped"     "$body" "THINKINGSECRET"
assert_not_contains "tool_use dropped"     "$body" "TOOLCALLJUNK"
assert_not_contains "tool_result dropped"  "$body" "TOOLRESULTJUNK"
assert_not_contains "second tool_result dropped" "$body" "MOREJUNK"
assert_not_contains "system entry dropped" "$body" "SYSTEMJUNK"
assert_not_contains "attachment dropped"   "$body" "ATTACHJUNK"

echo "test: stanza count matches the non-blank spoken turns (4)"
assert_equals "four stanzas written" "$(grep -c '^=== ' "$OUT")" "4"

echo "test: it reports what it did, and shrinks the input"
assert_contains "reports the output path" "$run_out" "$OUT"
assert_contains "reports turn count"      "$run_out" "turns=4"
if [ "$(wc -c < "$OUT")" -lt "$(wc -c < "$SRC")" ]; then ok "output smaller than input"; else no "output smaller than input"; fi

echo "test: AskUserQuestion questions and answers are kept"
ASK="$WORK/ask.jsonl"
{
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"QUESTIONONE","options":[{"label":"LABELA","description":"DESCA"},{"label":"LABELB"}]}]}}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"q1","content":"ANSWERONE"}]}}'
  # block-list result shape, beside an unrelated tool's result
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"q2","name":"AskUserQuestion","input":{"questions":[{"question":"QUESTIONTWO"}]}},{"type":"tool_use","id":"b1","name":"Bash","input":{"command":"TOOLCALLJUNK"}}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"b1","content":"TOOLRESULTJUNK"},{"type":"tool_result","tool_use_id":"q2","content":[{"type":"text","text":"ANSWERTWO"}]}]}}'
} > "$ASK"
bash "$DISTILL" "$ASK" "$WORK/ask.md" >/dev/null 2>&1
body="$(cat "$WORK/ask.md" 2>/dev/null || true)"
for want in QUESTIONONE LABELA DESCA LABELB ANSWERONE QUESTIONTWO ANSWERTWO; do
  assert_contains "$want kept" "$body" "$want"
done
assert_contains     "answers are labelled as user decisions" "$body" "=== USER DECISION"
assert_not_contains "other tool call still dropped"   "$body" "TOOLCALLJUNK"
assert_not_contains "other tool result still dropped" "$body" "TOOLRESULTJUNK"

echo "test: a message typed mid-turn is kept; other queued commands are not"
Q="$WORK/queued.jsonl"
{
  printf '%s\n' '{"type":"attachment","attachment":{"type":"queued_command","origin":{"kind":"human"},"prompt":"QUEUEDBYUSER"}}'
  printf '%s\n' '{"type":"attachment","attachment":{"type":"queued_command","origin":{"kind":"task-notification"},"prompt":"NOTIFJUNK"}}'
} > "$Q"
bash "$DISTILL" "$Q" "$WORK/queued.md" >/dev/null 2>&1
body="$(cat "$WORK/queued.md" 2>/dev/null || true)"
assert_contains     "typed-mid-turn message kept" "$body" "QUEUEDBYUSER"
assert_not_contains "task notification dropped"   "$body" "NOTIFJUNK"

echo "test: a compaction summary is dropped only when the original turns are there"
S='{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"SUMMARYQUOTE"}}'
printf '%s\n' '{"type":"user","message":{"role":"user","content":"ORIGINAL"}}' "$S" > "$WORK/compact.jsonl"
bash "$DISTILL" "$WORK/compact.jsonl" "$WORK/compact.md" >/dev/null 2>&1
assert_not_contains "summary after the originals dropped" "$(cat "$WORK/compact.md")" "SUMMARYQUOTE"
printf '%s\n' "$S" > "$WORK/only.jsonl"
bash "$DISTILL" "$WORK/only.jsonl" "$WORK/only.md" >/dev/null 2>&1
assert_contains "summary that is the only record kept" "$(cat "$WORK/only.md")" "SUMMARYQUOTE"

echo "test: feedback typed when rejecting a tool call is kept as the user's words"
REJ="$WORK/rej.jsonl"
{
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x1","is_error":true,"content":"The user doesn'"'"'t want to proceed with this tool use. BOILERPLATE. To tell you how to proceed, the user said:\nFEEDBACKONE"}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x2","is_error":true,"content":"Permission for this tool use was denied. BOILERPLATE. The user said:\nFEEDBACKTWO"}]}}'
  # a tool output that merely quotes the sentence is not the user speaking
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x3","content":"grep hit: the user said: QUOTEJUNK"}]}}'
} > "$REJ"
bash "$DISTILL" "$REJ" "$WORK/rej.md" >/dev/null 2>&1
body="$(cat "$WORK/rej.md" 2>/dev/null || true)"
assert_contains     "rejection feedback kept"     "$body" "FEEDBACKONE"
assert_contains     "permission feedback kept"    "$body" "FEEDBACKTWO"
assert_contains     "feedback is a USER turn"     "$body" "=== USER ==="
assert_not_contains "rejection boilerplate dropped" "$body" "BOILERPLATE"
assert_not_contains "quoted sentence ignored"     "$body" "QUOTEJUNK"

echo "test: a declined or unanswered question is not labelled a decision"
NA="$WORK/na.jsonl"
{
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"Q1"}]}},{"type":"tool_use","id":"q2","name":"AskUserQuestion","input":{"questions":[{"question":"Q2"}]}}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"q1","is_error":true,"content":"DECLINEDTEXT"}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"q2","content":"No response after 60s NOREPLY"}]}}'
} > "$NA"
bash "$DISTILL" "$NA" "$WORK/na.md" >/dev/null 2>&1
body="$(cat "$WORK/na.md" 2>/dev/null || true)"
assert_contains     "declined text kept"    "$body" "DECLINEDTEXT"
assert_contains     "no-response text kept" "$body" "NOREPLY"
assert_not_contains "neither is a decision" "$body" "USER DECISION"

echo "test: a malformed AskUserQuestion call does not abort the run"
BAD="$WORK/bad.jsonl"
{
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":"STRINGQ"}}]}}'
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"q2","name":"AskUserQuestion","input":{"questions":[{"question":"Q","options":["STRINGOPT"]}]}}]}}'
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"AFTERBAD"}}'
} > "$BAD"
bash "$DISTILL" "$BAD" "$WORK/bad.md" >/dev/null 2>&1; rc=$?
body="$(cat "$WORK/bad.md" 2>/dev/null || true)"
assert_equals   "exits 0" "$rc" "0"
for want in STRINGQ STRINGOPT AFTERBAD; do assert_contains "$want survives" "$body" "$want"; done

echo "test: errors exit non-zero"
if bash "$DISTILL" >/dev/null 2>&1;                     then no "no args exits non-zero";       else ok "no args exits non-zero"; fi
if bash "$DISTILL" "$WORK/nope.jsonl" >/dev/null 2>&1;  then no "missing file exits non-zero";  else ok "missing file exits non-zero"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
