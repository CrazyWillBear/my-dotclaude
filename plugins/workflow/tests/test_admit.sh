#!/usr/bin/env bash
#
# Tests for scripts/admit.sh — worktree, then the tier module (run-issue.sh) started at once
# for every tier, run-log `admitted`; --next fills MAX − busy slots from the REAL ready.sh and
# run-log.sh. The scripts run from a copied workflow dir whose run-issue.sh is a stub that logs
# its args; infra is a stub dir passed as ORCH_INFRA.
#
# Run: bash plugins/workflow/tests/test_admit.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_WF="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
WF="$WORK/wf"; mkdir -p "$WF"
for f in admit.sh run-env.sh ready.sh run-log.sh refresh-blockers.sh; do cp "$REAL_WF/$f" "$WF/"; done
ADMIT="$WF/admit.sh"; RUNLOG="$WF/run-log.sh"
# run-log.sh behind a probe: each append records whether the issue's pid and status files exist
# at that moment — the order of a step's effects (write-ahead `admitted`, a status consumed first).
mv "$WF/run-log.sh" "$WF/run-log-real.sh"
cat >"$WF/run-log.sh" <<'STUB'
#!/usr/bin/env bash
[ "$1" != "${STUB_RUNLOG_FAIL:-}" ] || { echo "run-log.sh: boom" >&2; exit 1; }
if [ "$1" = append ]; then
    d="$ORCH_RUN_ROOT/$2/issue-$(jq -r '.n' <<<"$4")"
    echo "$3 $(jq -r '.n' <<<"$4") pid=$([ -e "$d/pid" ] && echo y || echo n) status=$([ -e "$d/status" ] && echo y || echo n)" >>"$STUB_LOG.order"
fi
exec bash "$(dirname "$0")/run-log-real.sh" "$@"
STUB
# The module stub: logs its args, then lives as long as told (a module is a long-lived process).
cat >"$WF/run-issue.sh" <<'STUB'
#!/usr/bin/env bash
env | grep -E '^ORCH_(LOCKED|DEADLINE)=' >>"$STUB_LOG.env"
printf '%s\n' "$*" >>"$STUB_LOG.run"
sleep "${STUB_CHILD_SLEEP:-0}"
STUB

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in '$2')" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export HOME="$WORK/home" ORCH_RUN_ROOT="$WORK/runs"
unset CLAUDE_PROJECT_DIR ORCH_LOCKED ORCH_DEADLINE
INFRA="$WORK/infra"; mkdir -p "$INFRA"; export ORCH_INFRA="$INFRA"
cp "$SCRIPT_DIR/../../infra/scripts/common-git-dir.sh" "$INFRA/"   # the containment tripwire safe_git runs
cp "$SCRIPT_DIR/../../infra/scripts/env-pairs.sh" "$INFRA/"   # the real validator, as handle-report.sh uses it
export STUB_LOG="$WORK/log"
: >"$STUB_LOG.run"

REPO="$WORK/repo"
git init -q -b dev "$REPO"
git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
printf 'x\n' >"$REPO/f"; git -C "$REPO" add f; git -C "$REPO" commit -qm init
git -C "$REPO" branch orchestrate-r1

# 10 trivial, 11 standard (needs-browser), 12 complex blocked by 11, 13 standard, 14 standard
GRAPH="$WORK/graph.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":10,"title":"a","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]},
 {"n":11,"title":"b","state":"open","labels":["ready-for-agent","needs-browser"],"tier":"standard","body":"","comments":"","blockedBy":[]},
 {"n":12,"title":"c","state":"open","labels":["ready-for-agent"],"tier":"complex","body":"","comments":"","blockedBy":[11]},
 {"n":13,"title":"d","state":"open","labels":["ready-for-agent"],"tier":"standard","body":"","comments":"","blockedBy":[]},
 {"n":14,"title":"e","state":"open","labels":["ready-for-agent"],"tier":"standard","body":"","comments":"","blockedBy":[]}
],"blockerStates":{"11":"open"},"mockDebtOpen":[]}
JSON
mkenv() {   # mkenv <runid> <max>
    mkdir -p "$ORCH_RUN_ROOT/$1"
    cat >"$ORCH_RUN_ROOT/$1/run.env" <<EOF2
RUNID=$1
BASE_SHA=$(git -C "$REPO" rev-parse HEAD)
BASE_BRANCH=dev
BASE_REPO=$REPO
ORCH_BRANCH=orchestrate-r1
ORCH_WT=$WORK/orchwt
GRAPH=$GRAPH
MAX=$2
PRD=
SKIP_UNKNOWN=
EOF2
    # launch.sh's first record: a launched run always has a log.
    (cd "$REPO" && bash "$RUNLOG" append "$1" scope "$(jq -c '{issues: [.issues[].n]}' "$GRAPH")" >/dev/null)
}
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
mkenv r1 3
state() { (cd "$REPO" && bash "$RUNLOG" state "${1:-r1}"); }
run() { OUT="$(cd "$REPO" && bash "$ADMIT" "$@" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"; }
# logged <pattern> — the module log has a line with <pattern> (the module starts detached: poll)
logged() { for _ in $(seq 1 50); do grep -qF -- "$1" "$STUB_LOG.run" && return 0; sleep 0.1; done; return 1; }

echo "test: --next fills MAX slots: every tier starts its module at once"
PATH="$WORK/gitwrap:$PATH" run r1 --next
assert_equals "no worktree add or fast-forward runs holding the run lock's fd 9" "$(cat "$STUB_LOG.fd9" 2>/dev/null)" ""
assert_equals "exit 0" "$RC" "0"
assert_contains "trivial admitted" "$OUT" "admitted #10 tier=trivial"
assert_contains "standard admitted at once, no plan wait" "$OUT" "admitted #11 tier=standard"
assert_contains "third slot too" "$OUT" "admitted #13 tier=standard"
assert_not_contains "MAX=3 leaves #14 waiting" "$OUT" "#14"
assert_not_contains "#12 is blocked by #11" "$OUT" "#12"
assert_contains "in_flight from the log" "$(state)" "in_flight=10,11,13"
assert_contains "and the line after" "$OUT" "in-flight: 10,11,13"
if logged "standard 11 $REPO/.worktrees/r1/issue-11 $ORCH_RUN_ROOT/r1/issue-11"; then ok "run-issue.sh got tier, issue, worktree, run dir"
else no "run-issue.sh args: $(cat "$STUB_LOG.run")"; fi
assert_equals "its pid is recorded" "$(head -1 "$ORCH_RUN_ROOT/r1/issue-11/pid" | tr -d '0-9')" ""
assert_contains "admitted is logged BEFORE the module starts (a crash between reads as held, never a second admission)" \
    "$(cat "$STUB_LOG.order")" "admitted 11 pid=n"
assert_equals "the worktree is a real branch off orchestrate-r1" \
    "$(git -C "$REPO/.worktrees/r1/issue-11" rev-parse --abbrev-ref HEAD)" "issue-11"

assert_equals "the run lock's flags never reach a module (an entry point run inside it would skip the lock)" \
    "$(cat "$STUB_LOG.env" 2>/dev/null)" ""

echo "test: a full house admits nothing"
sleep 0.3; : >"$STUB_LOG.run"
run r1 --next
sleep 0.3
assert_equals "nothing started" "$(cat "$STUB_LOG.run")" ""
assert_equals "just the in-flight line" "$OUT" "in-flight: 10,11,13"

echo "test: a run log that cannot be read stops admission — never an empty in-flight set"
STUB_RUNLOG_FAIL=state run r1 --next
sleep 0.3
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot read the run log"
assert_equals "nothing started (an empty set would re-admit 10, 11, 13)" "$(cat "$STUB_LOG.run")" ""
STUB_RUNLOG_FAIL=state run r1 14
assert_equals "a single admission stops too" "$RC" "1"
assert_equals "and starts nothing" "$(sleep 0.3; cat "$STUB_LOG.run")" ""

echo "test: an admission the run log cannot record starts no module"
STUB_RUNLOG_FAIL=append run r1 14
sleep 0.3
assert_equals "exit 1" "$RC" "1"
assert_contains "says so" "$ERR" "error: cannot write the run log"
assert_equals "no module started (it would run unrecorded: never waited on, never stopped)" "$(cat "$STUB_LOG.run")" ""

echo "test: a merge frees a slot and satisfies a blocker"
(cd "$REPO" && bash "$RUNLOG" append r1 merged '{"n":11,"sha":"abc"}')
run r1 --next
assert_contains "the freed slot takes the lowest ready: #12, now unblocked" "$OUT" "admitted #12 tier=complex"
assert_not_contains "and only one slot was free" "$OUT" "#14"
if logged "complex 12 "; then ok "complex starts its module too"; else no "no complex module start"; fi

echo "test: nothing running and nothing admissible says why"
(cd "$REPO" && for n in 10 12 13 14; do bash "$RUNLOG" append r1 merged "{\"n\":$n,\"sha\":\"x\"}"; done)
run r1 --next
assert_equals "exit 0" "$RC" "0"
assert_contains "ready.sh's designed empty" "$OUT" "nothing-to-do:"

echo "test: the run lock is never held by a spawned worker"
mkenv r6 3; git -C "$REPO" branch orchestrate-r6 2>/dev/null
sed -i 's/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r6/' "$ORCH_RUN_ROOT/r6/run.env"
git -C "$REPO" worktree remove --force "$REPO/.worktrees/r1/issue-10" >/dev/null 2>&1; git -C "$REPO" branch -D issue-10 >/dev/null 2>&1
STUB_CHILD_SLEEP=20 run r6 10
assert_contains "admitted" "$OUT" "admitted #10"
OUT="$(cd "$REPO" && ORCH_LOCK_WAIT=2 bash "$ADMIT" r6 10 2>&1)"
assert_contains "the next call gets the lock while the module lives" "$OUT" "#10 is already admitted"
kill -- -"$(head -1 "$ORCH_RUN_ROOT/r6/issue-10/pid")" 2>/dev/null

echo "test: a stale issue-N branch from an earlier run is held, never built on"
mkenv r7 3; git -C "$REPO" branch orchestrate-r7 2>/dev/null
sed -i 's/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r7/' "$ORCH_RUN_ROOT/r7/run.env"
git -C "$REPO" worktree remove --force "$REPO/.worktrees/r1/issue-14" >/dev/null 2>&1
git -C "$REPO" checkout -q --orphan oldbase; git -C "$REPO" commit -qm old --allow-empty
git -C "$REPO" branch -f issue-14 oldbase
git -C "$REPO" checkout -q dev
run r7 14
assert_contains "held, naming the stale branch" "$OUT" "held #14 a stale issue-14 branch"
assert_contains "and the command that clears it" "$OUT" "git branch -m issue-14 prev/issue-14-old), then run handle-report.sh r7 --retry 14"
: >"$STUB_LOG.run"
run r7 14
assert_equals "a held issue is refused by the single-issue path" "$RC" "1"
assert_contains "and points at --retry" "$ERR" "#14 is held"
assert_not_contains "never re-held or started" "$OUT" "#14"

echo "test: refusals"
run r1 13; assert_equals "an admitted issue twice is refused" "$RC" "1"
run r1 99; assert_contains "an issue outside the graph is held, not spawned" "$OUT" "held #99"
run nope --next; assert_equals "an unlaunched run exits 1" "$RC" "1"
assert_contains "and says so" "$ERR" "no launched run"
run ../x --next; assert_equals "traversal runid exits 1" "$RC" "1"

# A second repo for the slot-accounting cases: the first one's branches and worktrees are spent.
REPO="$WORK/repo2"
git init -q -b dev "$REPO"
git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
printf 'x\n' >"$REPO/f"; git -C "$REPO" add f; git -C "$REPO" commit -qm init
git -C "$REPO" branch orchestrate-r8; git -C "$REPO" branch orchestrate-r9

echo "test: a pick that is HELD at admission does not use up a slot"
mkenv r8 2; sed -i 's/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r8/' "$ORCH_RUN_ROOT/r8/run.env"
git -C "$REPO" checkout -q --orphan oldbase; git -C "$REPO" commit -qm old --allow-empty
git -C "$REPO" branch -f issue-10 oldbase; git -C "$REPO" checkout -q dev
run r8 13
run r8 --next
assert_contains "the stale pick is held" "$OUT" "held #10 a stale issue-10 branch"
assert_contains "and the next ready issue still gets the free slot in the SAME pass" "$OUT" "admitted #11 tier=standard"

echo "test: a blocker that closed mid-run does NOT unblock its dependent: it waits for a relaunch"
mkdir -p "$WORK/bin"
printf '#!/usr/bin/env bash\necho CLOSED\n' >"$WORK/bin/gh"; chmod +x "$WORK/bin/gh"
GRAPH="$WORK/graph-live.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":20,"title":"f","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[99]},
 {"n":21,"title":"h","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{"99":"open"},"mockDebtOpen":[]}
JSON
mkenv r11 3; git -C "$REPO" branch orchestrate-r11; sed -i "s/^ORCH_BRANCH=.*/ORCH_BRANCH=orchestrate-r11/" "$ORCH_RUN_ROOT/r11/run.env"
PATH="$WORK/bin:$PATH" run r11 --next
assert_contains "says its dependents wait for a relaunch" "$OUT" "note: blocker #99 closed after launch — its code is on dev but not on orchestrate-r11, so its dependents (#20) are not admitted in this run: they wait for a relaunch after this run's PR is merged and dev pulled"
assert_not_contains "and never asks for a base merge" "$OUT" "merge-base"
assert_not_contains "nor a merge into the run branch" "$OUT" "into orchestrate-r11"
assert_contains "the rest of the run goes on in the same pass" "$OUT" "admitted #21 tier=trivial"
assert_not_contains "#20 is not admitted" "$OUT" "admitted #20"
assert_equals "graph records #99 as closed after launch" "$(jq -r '.blockerStates["99"]' "$GRAPH")" "closed-after-launch"
(cd "$REPO" && bash "$RUNLOG" append r11 merged '{"n":21,"sha":"x"}' >/dev/null)
PATH="$WORK/bin:$PATH" run r11 --next
assert_equals "with #21 merged, a clean end, not an error" "$RC" "0"
assert_contains "naming the wait" "$OUT" "nothing-to-do: nothing new to admit — waiting for a relaunch (a blocker closed after launch): #20"
assert_not_contains "and the note is said once" "$OUT" "note: blocker"

echo "test: the repo's provision.sh runs before the module starts; its pairs are stored for it"
REPO_MAIN="$REPO"; REPO="$WORK/repo-prov"
git init -q -b dev "$REPO"; git -C "$REPO" config user.email t@t.t; git -C "$REPO" config user.name t
mkdir "$REPO/.orchestrate"
cat >"$REPO/.orchestrate/provision.sh" <<'HOOK'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG.provision"
[ ! -e "$ORCH_RUN_ROOT/$1/deferred" ] || echo "$2" >>"$STUB_LOG.record-kept"
[ "$2" != 31 ] || { echo "no postgres" >&2; exit 3; }
[ "$2" != 33 ] || { echo "postgres://u:pw@h/db"; exit 0; }
echo "DATABASE_URL=postgres://secret/db$2"
HOOK
printf 'x\n' >"$REPO/f"; git -C "$REPO" add -A; git -C "$REPO" commit -qm init; git -C "$REPO" branch orchestrate-r1
GRAPH="$WORK/graph-prov.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":30,"title":"p","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]},
 {"n":31,"title":"q","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{},"mockDebtOpen":[]}
JSON
mkenv r12 3
: >"$STUB_LOG.run"
run r12 --next
assert_contains "#30 admitted" "$OUT" "admitted #30 tier=trivial"
assert_contains "provision ran with runid, issue, worktree" "$(cat "$STUB_LOG.provision")" "r12 30 $REPO/.worktrees/r12/issue-30"
assert_equals "the pair is stored in the issue's env file, where run-issue.sh reads it" \
    "$(tr '\0' '|' <"$ORCH_RUN_ROOT/r12/issue-30/env")" "DATABASE_URL=postgres://secret/db30|"
assert_contains "a failing hook holds the issue with its message" "$OUT" "held #31 provision.sh failed: no postgres"
sleep 0.3
assert_not_contains "and no module starts for it" "$(cat "$STUB_LOG.run")" " 31 "
assert_not_contains "values never reach the output" "$OUT" "postgres://secret"
assert_equals "the pairs file is 0600" "$(stat -c %a "$ORCH_RUN_ROOT/r12/issue-30/env")" "600"

echo "test: a worktree cut before the run branch moved is fast-forwarded before the worker starts"
python3 - "$GRAPH" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
g["issues"].append({"n": 32, "title": "r", "state": "open", "labels": ["ready-for-agent"], "tier": "standard", "body": "", "comments": "", "blockedBy": []})
json.dump(g, open(sys.argv[1], "w"))
PY
git -C "$REPO" worktree add -q -b issue-32 "$REPO/.worktrees/r12/issue-32" orchestrate-r1
NEW="$(git -C "$REPO" commit-tree -p orchestrate-r1 -m moved "orchestrate-r1^{tree}")"
git -C "$REPO" update-ref refs/heads/orchestrate-r1 "$NEW"
run r12 --next
assert_contains "#32 admitted" "$OUT" "admitted #32"
assert_equals "its worktree caught up with the run branch" "$(git -C "$REPO/.worktrees/r12/issue-32" rev-parse HEAD)" "$NEW"

echo "test: a stray provision.sh stdout line holds the issue without quoting it; a spent budget defers"
python3 - "$GRAPH" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
g["issues"] += [{"n": n, "title": "s", "state": "open", "labels": ["ready-for-agent"], "tier": "trivial", "body": "", "comments": "", "blockedBy": []} for n in (33, 34)]
json.dump(g, open(sys.argv[1], "w"))
PY
ORCH_BUDGET=30 run r12 --next
assert_contains "no time left → deferred, not held" "$OUT" "deferred #33"
assert_equals "and recorded, so stop-guard.sh keeps the session on it" "$(ls "$ORCH_RUN_ROOT/r12/deferred" 2>/dev/null)" "$ORCH_RUN_ROOT/r12/deferred"
assert_not_contains "and not held" "$OUT" "held #33"
run r12 --next
assert_contains "a stray line holds it" "$OUT" "held #33 provision.sh printed a line that is not a valid NAME=VALUE pair"
assert_equals "it outlasts the retry itself: a call killed while provisioning loses nothing" "$(head -1 "$STUB_LOG.record-kept" 2>/dev/null)" "33"
assert_equals "the retrying pass clears the record" "$(ls "$ORCH_RUN_ROOT/r12/deferred" 2>/dev/null)" ""
assert_not_contains "without quoting the credential" "$OUT$(cat "$ORCH_RUN_ROOT/r12/log.jsonl" 2>/dev/null)" "pw@h"

echo "test: a deferred pick with nothing in flight stops instead of re-running itself forever"
GRAPH="$WORK/graph-defer.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":41,"title":"d","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{},"mockDebtOpen":[]}
JSON
mkenv r14 3
OUT="$(cd "$REPO" && ORCH_BUDGET=30 timeout 60 bash "$ADMIT" r14 --next 2>&1)"; RC=$?
assert_equals "it terminates" "$RC" "0"
assert_contains "says it deferred" "$OUT" "deferred #41"
assert_contains "and to call again" "$OUT" "waiting: a pick was deferred"

echo "test: the hook's kill grace counts against the call's budget"
GRAPH="$WORK/graph-grace.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":42,"title":"g","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{},"mockDebtOpen":[]}
JSON
mkenv r16 3
OUT="$(cd "$REPO" && ORCH_BUDGET=50 PROVISION_TIMEOUT=10 HOOK_KILL_AFTER=30 bash "$ADMIT" r16 --next 2>&1)"
assert_contains "10 s of hook + 30 s grace + 20 s margin does not fit 50 s: deferred" "$OUT" "deferred #42"

echo "test: a pending post-fold fix pauses admission"
GRAPH="$WORK/graph-pf.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":40,"title":"e","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{},"mockDebtOpen":[]}
JSON
mkenv r13 3
mkdir -p "$ORCH_RUN_ROOT/r13/issue-99"; printf 'post-fold\n' >"$ORCH_RUN_ROOT/r13/issue-99/paused"
: >"$STUB_LOG.run"
run r13 --next
assert_contains "says why it waits" "$OUT" "while #99's post-fold fix is pending"
assert_not_contains "admits nothing" "$OUT" "admitted #"
sleep 0.3
assert_equals "and starts nothing" "$(cat "$STUB_LOG.run")" ""
rm -f "$ORCH_RUN_ROOT/r13/issue-99/paused"
run r13 --next
assert_contains "it admits once the fix landed (so the guard was what stopped it)" "$OUT" "admitted #40"

echo "test: a merger's committed, unpassed merge pauses admission too; a bare conflict does not"
GRAPH="$WORK/graph-cm.json"
cat >"$GRAPH" <<'JSON'
{"issues":[
 {"n":43,"title":"m","state":"open","labels":["ready-for-agent"],"tier":"trivial","body":"","comments":"","blockedBy":[]}
],"blockerStates":{},"mockDebtOpen":[]}
JSON
git -C "$REPO" worktree add -q -b orchestrate-r15 "$WORK/orch15" HEAD
mkenv r15 3; sed -i "s|^ORCH_WT=.*|ORCH_WT=$WORK/orch15|; s|^ORCH_BRANCH=.*|ORCH_BRANCH=orchestrate-r15|" "$ORCH_RUN_ROOT/r15/run.env"
mkdir -p "$ORCH_RUN_ROOT/r15/issue-99"; echo conflict >"$ORCH_RUN_ROOT/r15/issue-99/paused"
git -C "$WORK/orch15" rev-parse HEAD >"$ORCH_RUN_ROOT/r15/issue-99/check.base"
git -C "$WORK/orch15" -c user.email=t@t.t -c user.name=t commit -q --allow-empty -m "merger's merge"
run r15 --next
assert_contains "says why it waits" "$OUT" "while #99's post-fold merge is committed and has not passed"
assert_not_contains "admits nothing" "$OUT" "admitted #"
git -C "$WORK/orch15" rev-parse HEAD >"$ORCH_RUN_ROOT/r15/issue-99/check.base"   # nothing above it
run r15 --next
assert_contains "an uncommitted conflict keeps admitting" "$OUT" "admitted #43"
REPO="$REPO_MAIN"

echo "test: an unreviewed build is re-admitted at the tier that built it, and says so in the run log"
git -C "$REPO" branch -f orchestrate-r1 HEAD >/dev/null
GRAPH="$WORK/graph.json"; mkenv r16 3; : >"$STUB_LOG.run"
for e in 'admitted {"n":14,"tier":"standard"}' 'escalated {"n":14,"from":"standard","to":"complex"}' \
         'held {"n":14,"why":"x"}' 'released {"n":14}'; do
    (cd "$REPO" && bash "$RUNLOG" append r16 "${e%% *}" "${e#* }" >/dev/null)
done
mkdir -p "$ORCH_RUN_ROOT/r16/issue-14"; echo sha >"$ORCH_RUN_ROOT/r16/issue-14/built"
run r16 14
assert_contains "at complex, not the label's standard" "$OUT" "admitted #14 tier=complex"
assert_equals "the log carries it, so escalation and resume see it too" \
    "$(cd "$REPO" && bash "$RUNLOG" replay r16 | jq -r 'select(.event == "admitted") | .to // "none"' | tail -1)" "complex"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
