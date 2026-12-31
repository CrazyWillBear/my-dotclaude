#!/usr/bin/env bash
#
# Tests for scripts/link-kit.sh — the SessionStart hook that points
# ~/.claude/kit/infra at this plugin's root, the one fixed address other plugins
# call infra's scripts through. Every case runs the real hook against a fake HOME.
#
# Run: bash plugins/infra/tests/test_link-kit.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_P="$(cd "$SCRIPT_DIR/.." && pwd -P)"
HOOK="$ROOT_P/scripts/link-kit.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
unset CLAUDE_CONFIG_DIR CLAUDE_BOX_ROOT
LINK="$HOME/.claude/kit/infra"
BOXES="$HOME/.claude/kit/boxes"
PT_LINK="$HOME/.claude/kit/personal-tools"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

# run [hook-path] — run the hook, set OUT / ERR / RC.
run() { OUT="$(bash "${1:-$HOOK}" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"; }

# ---------------------------------------------------------------------------
echo "test: a fresh HOME gets the link, silently"
run
assert_equals "fresh: exit 0" "$RC" "0"
assert_equals "fresh: stdout empty" "$OUT" ""
assert_equals "fresh: link targets the plugin root" "$(readlink "$LINK")" "$ROOT_P"

echo "test: running twice is safe"
run
assert_equals "twice: exit 0" "$RC" "0"
assert_equals "twice: same target" "$(readlink "$LINK")" "$ROOT_P"

echo "test: no HOME at all -> fails where it can say why, not on an unbound variable"
# systemd units, `env -i` and some hook harnesses run without HOME, and this hook runs
# under `set -u`: a bare $HOME expansion aborts before any of its own handling runs.
OUT="$(env -u HOME bash "$HOOK" 2>"$WORK/err")"
RC=$?
ERR="$(cat "$WORK/err")"
assert_equals "no HOME: exits 1 rather than aborting" "$RC" "1"
case "$ERR" in
    *"unbound variable"*) no "no HOME: aborted on an unbound \$HOME" ;;
    *) ok "no HOME: no unbound-variable abort" ;;
esac

echo "test: a stale link is repointed"
mkdir -p "$WORK/other"
ln -sfn "$WORK/other" "$LINK"
run
assert_equals "stale: exit 0" "$RC" "0"
assert_equals "stale: repointed" "$(readlink "$LINK")" "$ROOT_P"

echo "test: a dangling link is repointed"
ln -sfn "$WORK/gone" "$LINK"
run
assert_equals "dangling: exit 0" "$RC" "0"
assert_equals "dangling: repointed" "$(readlink "$LINK")" "$ROOT_P"

echo "test: run through the link, the target is still the real root"
run "$LINK/scripts/link-kit.sh"
assert_equals "via link: exit 0" "$RC" "0"
assert_equals "via link: not a self-link" "$(readlink "$LINK")" "$ROOT_P"

echo "test: the worker boxes are built, one per role"
rm -rf "$LINK"
run
assert_equals "boxes: exit 0" "$RC" "0"
assert_equals "boxes: stdout empty" "$OUT" ""
for role in implementer planner reviewer; do
    assert_equals "$role: credentials symlinked to the user's" \
        "$(readlink "$BOXES/$role/.credentials.json")" "$HOME/.claude/.credentials.json"
    if cmp -s "$BOXES/$role/CLAUDE.md" "$ROOT_P/boxes/$role/CLAUDE.md"; then
        ok "$role: CLAUDE.md copied from the plugin"; else no "$role: CLAUDE.md not copied"; fi
    if jq -e . "$BOXES/$role/settings.json" >/dev/null 2>&1; then
        ok "$role: settings.json is valid JSON"; else no "$role: settings.json invalid"; fi
done
assert_equals "implementer: worktree-guard hook on Edit|Write|NotebookEdit" \
    "$(jq -r '.hooks.PreToolUse[0].matcher' "$BOXES/implementer/settings.json")" "Edit|Write|NotebookEdit"
assert_contains "implementer: the hook runs worktree-guard through the kit link" \
    "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$BOXES/implementer/settings.json")" \
    '.claude/kit/personal-tools/scripts/worktree-guard.sh'
for role in implementer planner reviewer; do
    assert_equals "$role: auto-memory off" "$(jq -c '.autoMemoryEnabled' "$BOXES/$role/settings.json")" "false"
done
for role in planner reviewer; do
    assert_equals "$role: no hooks" "$(jq -c '.hooks' "$BOXES/$role/settings.json")" "null"
done
for role in implementer planner reviewer; do
    assert_equals "$role: the account's synced plugins and skills stay out" \
        "$(jq -c '[.syncClaudeAiPlugins, .syncClaudeAiSkills]' "$BOXES/$role/settings.json")" "[false,false]"
    assert_equals "$role: five-minute cache, no bundled skills" "$(jq -c '.env' "$BOXES/$role/settings.json")" \
        '{"FORCE_PROMPT_CACHING_5M":"1","CLAUDE_CODE_DISABLE_BUNDLED_SKILLS":"1"}'
done

echo "test: the box CLAUDE.md files are minimal — no consult, deviation or report machinery"
for role in implementer planner reviewer; do
    md="$(cat "$BOXES/$role/CLAUDE.md" 2>/dev/null)"
    assert_not_contains "$role: no Consult" "$md" "Consult"
    assert_not_contains "$role: no Deviation" "$md" "Deviation"
    assert_not_contains "$role: no Report heading" "$md" "## Report"
done
assert_contains "planner: records what it learned" "$(cat "$BOXES/planner/CLAUDE.md")" '`## Context notes`'

echo "test: a box that refreshed its token hands the newer file back, then is re-linked"
cred() { printf '{"claudeAiOauth":{"accessToken":"a","refreshToken":"%s","expiresAt":%s}}\n' "$1" "$2"; }
printf '{"claudeAiOauth":{"accessToken":"a","refreshToken":"main","expiresAt":1000},"mcpOAuth":{"srv":"user-newest"}}\n' >"$HOME/.claude/.credentials.json"
rm -f "$BOXES/planner/.credentials.json"; cred planner 2000 >"$BOXES/planner/.credentials.json"
rm -f "$BOXES/reviewer/.credentials.json"; cred reviewer 3000 >"$BOXES/reviewer/.credentials.json"
run
assert_contains "the LATEST expiry across the boxes wins, whatever the box order" "$(cat "$HOME/.claude/.credentials.json")" '"refreshToken":"reviewer"'
assert_contains "the user's MCP tokens are kept, not reverted to the box snapshot" "$(cat "$HOME/.claude/.credentials.json")" '"srv":"user-newest"'
assert_equals "the user's file stays private" "$(stat -c %a "$HOME/.claude/.credentials.json")" "600"
for role in planner reviewer; do
    assert_equals "$role is a symlink again" "$(readlink "$BOXES/$role/.credentials.json")" "$HOME/.claude/.credentials.json"
done
rm -f "$BOXES/planner/.credentials.json"; cred planner 2500 >"$BOXES/planner/.credentials.json"
run
assert_contains "an OLDER box file never overwrites the user's" "$(cat "$HOME/.claude/.credentials.json")" '"refreshToken":"reviewer"'
rm -f "$BOXES/planner/.credentials.json"; printf '{"claudeAiOauth":{"accessToken":"","expiresAt":9999}}\n' >"$BOXES/planner/.credentials.json"
run
assert_contains "a cleared box file (no refresh token) is never copied" "$(cat "$HOME/.claude/.credentials.json")" '"refreshToken":"reviewer"'

echo "test: each box gets its contract plus the user's global CLAUDE.md, minus Worktrees"
printf '# G\nINTRO-LINE\n\n## Kept\nKEPT-LINE\n\n## Worktrees\n\nWT-LINE\n```bash\n# a comment, not a heading\ngit worktree add WT-FENCED\n```\n### sub\nWT-SUB\n\n## After\nAFTER-LINE\n' >"$HOME/.claude/CLAUDE.md"
run
for role in implementer planner reviewer; do
    md="$(cat "$BOXES/$role/CLAUDE.md")"
    assert_contains "$role: contract first" "$(head -1 "$BOXES/$role/CLAUDE.md")" "$(head -1 "$ROOT_P/boxes/$role/CLAUDE.md")"
    assert_contains "$role: global intro" "$md" "INTRO-LINE"
    assert_contains "$role: global section" "$md" "KEPT-LINE"
    assert_contains "$role: section after Worktrees" "$md" "AFTER-LINE"
    assert_not_contains "$role: no Worktrees section" "$md" "WT-LINE"
    assert_not_contains "$role: nor its subsections" "$md" "WT-SUB"
    assert_not_contains "$role: nor a fenced comment's tail" "$md" "WT-FENCED"
done
rm -f "$HOME/.claude/CLAUDE.md"
run
assert_not_contains "no global file: contract only" "$(cat "$BOXES/planner/CLAUDE.md")" "KEPT-LINE"

# The box build drops the global section by this exact heading: a rename would leak it to workers.
echo "test: the shipped global CLAUDE.md still has the heading the box build drops"
GLOBAL="$ROOT_P/../../global/CLAUDE.md"
assert_equals "## Worktrees heading" "$(grep -cx '## Worktrees' "$GLOBAL")" "1"
assert_equals "Code Quality heading" \
    "$(grep -cxF '## Code Quality (INCREDIBLY IMPORTANT, READ CAREFULLY!!!)' "$GLOBAL")" "1"

echo "test: a plan the implementer wrote itself approves nothing"
assert_contains "self-written plans" "$(cat "$ROOT_P/boxes/implementer/CLAUDE.md")" 'a plan you wrote yourself approves nothing'

echo "test: the contracts translate ask-first and rank Ponytail below the quality rules"
assert_contains "implementer: ask-first becomes needs-human" "$(cat "$ROOT_P/boxes/implementer/CLAUDE.md")" 'needs-human'
assert_contains "implementer: issue/PRD counts as approval" "$(cat "$ROOT_P/boxes/implementer/CLAUDE.md")" 'counts as approved'
assert_contains "planner: ask-first goes under Risks" "$(cat "$ROOT_P/boxes/planner/CLAUDE.md")" 'counts as approved'
for role in implementer planner; do
    assert_contains "$role: ponytail is ranked" "$(cat "$ROOT_P/boxes/$role/CLAUDE.md")" 'pick clearer'
done

echo "test: ponytail is linked from installed_plugins.json, and unlinked when gone"
PONY_LINK="$HOME/.claude/kit/ponytail"
mkdir -p "$WORK/cache/ponytail/1.0" "$HOME/.claude/plugins"
jq -n --arg p "$WORK/cache/ponytail/1.0" '{plugins: {"ponytail@ponytail": [{installPath: $p}]}}' \
    >"$HOME/.claude/plugins/installed_plugins.json"
run
assert_equals "ponytail linked" "$(readlink "$PONY_LINK")" "$WORK/cache/ponytail/1.0"
for role in implementer planner; do
    # Without this flag ponytail's SessionStart tells the worker to offer statusline setup.
    if [ -e "$BOXES/$role/.ponytail-statusline-nudged" ]; then ok "$role: statusline nudge off"; else no "$role: statusline nudge on"; fi
done
printf '{"plugins":{}}\n' >"$HOME/.claude/plugins/installed_plugins.json"
run
assert_equals "uninstalled: link removed" "$(readlink "$PONY_LINK")" ""

echo "test: a real directory at the ponytail link is refused, not linked into"
jq -n --arg p "$WORK/cache/ponytail/1.0" '{plugins: {"ponytail@ponytail": [{installPath: $p}]}}' \
    >"$HOME/.claude/plugins/installed_plugins.json"
mkdir -p "$PONY_LINK"
run
assert_contains "real dir: stderr names the path" "$ERR" "$PONY_LINK"
if [ ! -e "$PONY_LINK/1.0" ]; then ok "real dir: no link nested inside"; else no "real dir: nested link created"; fi
rmdir "$PONY_LINK"

echo "test: CLAUDE_BOX_ROOT moves the boxes"
CLAUDE_BOX_ROOT="$WORK/alt-boxes" run
if [ -f "$WORK/alt-boxes/reviewer/CLAUDE.md" ]; then ok "box root override honoured"; else no "box root override ignored"; fi

echo "test: box transcripts older than 7 days are pruned, newer ones kept"
mkdir -p "$BOXES/implementer/projects/p"
touch -d '10 days ago' "$BOXES/implementer/projects/p/old.jsonl"
touch "$BOXES/implementer/projects/p/new.jsonl"
run
if [ ! -e "$BOXES/implementer/projects/p/old.jsonl" ]; then ok "old transcript pruned"; else no "old transcript kept"; fi
if [ -e "$BOXES/implementer/projects/p/new.jsonl" ]; then ok "new transcript kept"; else no "new transcript pruned"; fi

echo "test: personal-tools linked from the checkout sibling"
assert_equals "checkout: linked to the sibling plugin" "$(readlink "$PT_LINK")" "$(cd "$ROOT_P/../personal-tools" && pwd -P)"

echo "test: personal-tools linked from installed_plugins.json when there is no sibling"
FAKE="$WORK/cache/infra/9.9.9"
mkdir -p "$FAKE/scripts" "$WORK/cache/personal-tools/9.9.9/scripts"
cp "$HOOK" "$FAKE/scripts/link-kit.sh"
cp -r "$ROOT_P/boxes" "$FAKE/boxes"
mkdir -p "$HOME/.claude/plugins"
jq -n --arg p "$WORK/cache/personal-tools/9.9.9" \
    '{plugins: {"personal-tools@my-dotclaude": [{installPath: $p}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
run "$FAKE/scripts/link-kit.sh"
assert_equals "marketplace: exit 0" "$RC" "0"
assert_equals "marketplace: linked to installPath" "$(readlink "$PT_LINK")" "$WORK/cache/personal-tools/9.9.9"
# Put the real link back for the cases below.
run

echo "test: another plugin calls infra's scripts through the link"
printf 'No findings.\n' >"$WORK/clean-review.txt"
assert_equals "review-counts.sh via link reads a clean review" \
    "$(bash "$LINK/scripts/review-counts.sh" "$WORK/clean-review.txt" 2>"$WORK/err")" "0 high, 0 medium, 0 low"

echo "test: a real directory in the way is refused, never deleted"
rm -f "$LINK"
mkdir -p "$LINK"
touch "$LINK/marker"
run
assert_equals "real dir: exit 1" "$RC" "1"
assert_contains "real dir: stderr names the path" "$ERR" "$LINK"
if [ -f "$LINK/marker" ]; then ok "real dir: contents survive"; else no "real dir: contents deleted"; fi
if [ ! -e "$LINK/infra" ]; then ok "real dir: no link nested inside"; else no "real dir: nested infra link created"; fi

echo "test: hooks.json runs the hook on SessionStart"
assert_equals "SessionStart command" \
    "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$ROOT_P/hooks/hooks.json" 2>/dev/null)" \
    'bash "${CLAUDE_PLUGIN_ROOT}/scripts/link-kit.sh"'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
