#!/usr/bin/env bash
#
# post-check.sh — the repo's .orchestrate/post-fold.sh (launch commit) on the orchestration worktree,
# run detached by run-env.sh start_check so it can outlast any Bash call.
#
# Usage: post-check.sh <issue-dir> <runid> <issue> <timeout-seconds>
#
# Leaves the hook's output in <issue-dir>/check.log and, only once it has ended, `<status> <seconds
# it ran> <timeout>` in <issue-dir>/check.rc. No check.rc and no live process: it died partway, and
# handle-report.sh --wait starts it again.

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

[ $# -eq 4 ] || die "usage: post-check.sh <issue-dir> <runid> <issue> <timeout-seconds>"
DIR="$1"; N="$3"; LIMIT="$4"
load_run "$2"
HOOK="$(mktemp)" || die "cannot create a temp file"
trap 'rm -f "$HOOK"' EXIT
repo_hook post-fold "$HOOK" || die "no .orchestrate/post-fold.sh in the launch commit"
cd "$ORCH_WT" || die "no orchestration worktree at $ORCH_WT"
START="$(date +%s)"
hook_run "$LIMIT" bash "$HOOK" "$RUNID" "$N" "$ORCH_WT" >"$DIR/check.log" 2>&1 </dev/null
RC=$?
printf '%s %s %s\n' "$RC" "$(( $(date +%s) - START ))" "$LIMIT" >"$DIR/check.rc.tmp" && mv -f "$DIR/check.rc.tmp" "$DIR/check.rc"
