#!/usr/bin/env bash
#
# escalate.sh — should this worker (codex or boxed claude) be replaced by the next model in its tier's
# chain, and why? Decided from artifacts that already exist. It NEVER asks the worker:
# a cheap model must not grade its own competence, and a wedged one cannot (#104).
#
# Usage:
#   bash escalate.sh <runid> <issue> <tier> <worktree> --base BRANCH [--attempt N] [--dry-run]
#
# Output: ONE line on stdout — `<reason>: <detail>` — when a signal fires, NOTHING when
# none does. Exit 0 either way. Exit 1 only when it cannot read what it needs (bad usage,
# an unreadable worktree, a thread it could not fetch). Both backends are judged the same way;
# the run dir's `backend` file only picks the parser for occupancy and the handoff tail. An
# attempt AT THE TOP of its chain (attempt+1 >= implementer_chain, asked of resolve-tier.sh)
# is never escalated for review-cap — there is nowhere stronger to go, so its fix rounds run
# on until the backstop or no-progress ends the loop. Every other signal still fires there,
# and the orchestrator drains (spawn.sh refuses the respawn).
#
# On a hit it also POSTS the mechanical `**Handoff**` comment — the reason, the commits on
# the branch since base, and the worker's last activity from its event log — unless one for
# this attempt is already on the thread (this runs on every wake, and a respawn takes a
# moment). `--dry-run` prints the reason and posts nothing. The orchestrator then stops the
# worker and respawns at attempt+1 on the SAME worktree (spawn.sh --attempt); at the top of
# the chain it drains, as `failed` does today.
#
# Signals, any one sufficient, checked in this order:
#   backstop      the bound on this issue's loop: every round line in the run-dir ledger,
#                  across attempts and backends (default 6). Prints `backstop: …` and exits
#                  before all other signals; no handoff, mark or respawn.
#   failed         the worker reported `failed`, exited non-zero, or died with no exit code
#   quota          a failed exit carries a usage-limit error in events.jsonl; every codex
#                  model shares that quota, so the orchestrator skips remaining codex positions
#   deviation-cap  the worker is paused on a deviation (status `escalate`, note beginning
#                  `deviation:`) and this attempt already used its consults (cap 2): the
#                  third deviation escalates rather than drawing a third consult. Consults
#                  are counted from the thread's `**Consult N**` headings, which
#                  consult.sh posts; a worker forging one only escalates itself sooner and
#                  cannot remove one, so the thread is safe to read for THIS signal.
#   no-progress   NOT an escalation: after a recurrence fire and a `**Consult N**` containing
#                  `**Decision**`, a later review that does not reduce high + medium findings
#                  from the prior round prints `no-progress: …` and ends the issue loop — no
#                  handoff, mark or respawn.
#   blocked        never a signal; missing infrastructure is handled by the orchestrator
#   recurrence     NOT an escalation: the same high/medium area in each of the newest
#                  ESCALATE_RECURRENCE_WINDOW rounds of this attempt (the ledger past
#                  rounds_mark). Area = the finding's path without its `:line`, or its
#                  title (whitespace-collapsed, lowercased) when it has no path; lows are
#                  listed, not fixed, so they recur by design and never count. Prints
#                  `recurrence: <area>` and exits: no handoff, no mark, no respawn — the
#                  orchestrator runs `consult.sh decide`, then the next fix round at the
#                  SAME attempt (#116). Fires once per area per attempt (`$RUNDIR/recurrence`,
#                  one `<attempt><TAB><round><TAB><area>` line per fire) and uses up its
#                  round: later wakes on the same newest round stay quiet (no review-cap
#                  Handoff, no second area's decide) until the fix round's review lands a
#                  new one. Skipped once this attempt's consults reach the cap — a decide is
#                  a consult — so review-cap takes over.
#   review-cap     the ESCALATE_REVIEW_CAP-th review round within this attempt (default 2:
#                  the first fix round's review) still has high or medium findings — the fix session is
#                  spawned at the next chain position. Never at the top of the chain. With the shipped luna → opus/sonnet
#                  chains a codex build with findings is fixed on claude from fix round 1;
#                  luna builds fine but its fix rounds did not converge (PRD #70 ran 5–6
#                  rounds per issue). Set 2 to give the codex cell one fix round first.
#                  Counted from `$RUNDIR/rounds`, the ledger the review wrappers append
#                  (round lines `<round> <H> high, <M> medium, <L> low`; the
#                  `finding<TAB>…` entries beside them — #110 — are not rounds), NEVER
#                  from the thread: a worker can post a comment headed
#                  `**Review round 99** — 0 high…` and cannot touch the run dir. Rounds are counted inside the attempt (the
#                  ledger position recorded at the last handoff), not off the review number,
#                  which runs 1..N across the whole run: every position gets its own count.
#
# THE THREAD SIGNALS ARE SCOPED TO THIS ATTEMPT. Issue comments are permanent, so a third
# deviation would otherwise fire on every wake forever and walk the whole chain in three
# wakes without the replacement ever working. Only comments after the last handoff count:
# each attempt is judged on evidence it produced. THE ANCHOR LIVES IN THE RUN DIR, not on
# the thread: when this script posts a handoff it records `{attempt, mark}` (the comment
# count at that moment) in `$RUNDIR/handoff.json`, and later wakes scan `comments[mark:]`.
# (Holds for a CODEX worker, whose sandbox cannot reach the run dir. A claude worker runs
# with bypassPermissions and could write it — the accepted not-a-sandbox gap, docs/swarm-
# design.md § Roster.) A codex worker may post comments (`gh issue comment` is allowed) but cannot reach the run dir,
# so it cannot post a fake `**Handoff**` to reset its own count — which is what anchoring
# on the thread would have allowed (review round 2). The same record is what stops a
# handoff being posted twice for one attempt. (`failed` needs no scoping — spawn.sh clears
# `exit` and `last-message.txt` on every respawn.)
#   occupancy      the worker's context is at or above the threshold (256K) — only while
#                  it is running, or paused on a deviation (a resume would land in a full
#                  window). A finished worker's last figure says nothing about the FRESH
#                  session a fix round is.
#   stall          the process is alive, no exit code, and the EVENT LOG has not changed
#                  for the stall window (20 min). Event-log staleness, not worktree mtime:
#                  the log is touched on every action, the worktree only on writes. NOT
#                  while `$RUNDIR/reviewing` exists: the wrapper writes it once the worker
#                  process has exited and the sibling reviewer is running — the log is
#                  frozen then by design, and `exit` lands only after the review.
#                  NOR while the worker's process tree is busy: a long test run is one tool
#                  call and writes no events — counted by the ORCH_WORKER tag too, since a
#                  `setsid nohup` suite leaves the tree. "Busy" = it used >= ESCALATE_ACTIVE_TICKS
#                  (100 = 1 CPU-second) since an earlier sample (`cpu-ticks`, taken by dry runs too).
#
# WHERE OCCUPANCY COMES FROM. A CLAUDE worker's stream carries `message.usage` on every
# `assistant` event; the last one's input + cache_read + cache_creation is the live context.
# For CODEX: `events.jsonl`'s `turn.completed` usage block is the TURN'S
# CUMULATIVE input (a real run: 2.9M over one turn), not the context size, and it lands
# only when the turn ends. Codex writes the live per-request figure to the worker's own
# rollout under ~/.codex/sessions as `token_count` events carrying `last_token_usage`
# (verified against a real luna worker: last input 174,404 of a 258,400 window). The
# rollout is joined by the thread id `events.jsonl` already records. Same formula as the
# watchdog's: input + cache write (codex's `cached_input_tokens` is a SUBSET of input).
#
# Thresholds are starting values (PRD #104 § Further notes) — revisit once the run log has
# real counts:
#   ESCALATE_ACTIVE_TICKS=100  ESCALATE_STALL_MINUTES=20  ESCALATE_OCCUPANCY_TOKENS=256000  ESCALATE_CONSULT_CAP=2
#   ESCALATE_RECURRENCE_WINDOW=2  ESCALATE_ROUND_BACKSTOP=6 (review rounds per issue, every attempt)
#   ESCALATE_REVIEW_CAP=2 (which review of an attempt, still carrying high/medium, escalates)
#   ESCALATE_REVIEW_MINUTES=45 (the post-build review's own budget — see `reviewing` below;
#   ALSO documented in plugins/infra/README.md and SKILL.md's threshold lists — keep in sync)
# Seams: CODEX_RUN_ROOT (the run dirs), CODEX_SESSIONS_ROOT (the rollouts), and — since the
# backend is now resolved, not inferred — RESOLVE_TIER_ROOT / CLAUDE_CONFIG_DIR, whose table
# decides whether this script runs at all for a given attempt.
#
# `$RUNDIR/.started` is written once by spawn.sh, at the FIRST spawn of a run, and never
# rewritten by a respawn — it floors the deviation/consult window for an issue's very first
# evaluation (no `handoff.json` yet) at when THIS run began, so `**Consult**` comments a
# PREVIOUS /orchestrate run left on the thread (permanent, unlike the run dir) cannot count
# against this one. Every later evaluation is scoped by `handoff.json`'s own mark instead.
#
# `$RUNDIR/rounds`, `$RUNDIR/recurrence` AND `$RUNDIR/.started` are residuals, accepted: a worker able to reach the
# run dir (the non-default CODEX_RUN_ROOT threat model this script's siblings already name)
# could truncate `rounds` to hide a review's findings from review-cap, or future-date
# `.started` to make every comment on the thread read as pre-run and permanently empty the
# deviation-cap window. Neither is cleared or re-verified, unlike review.txt, because —
# unlike review.txt — both must SURVIVE across fix rounds/respawns; on the default run root
# both sit outside every writable root, the same acceptance spawn.sh's wrapper gives
# review-checkout/review-scratch's parent directory.

set -uo pipefail

die() { echo "error: $*" >&2; exit 1; }

USAGE="usage: escalate.sh <runid> <issue> <tier> <worktree> --base BRANCH [--attempt N] [--dry-run]"
RUNID="${1:-}"; ISSUE="${2:-}"; ISSUE="${ISSUE#\#}"; TIER="${3:-}"; WORKTREE="${4:-}"
shift 4 2>/dev/null || die "$USAGE"
BASE=""; ATTEMPT=0; DRY=""
while [ $# -gt 0 ]; do
    case "$1" in
        --base)    [ $# -ge 2 ] || die "--base needs a value";    BASE="$2";    shift 2 ;;
        --attempt) [ $# -ge 2 ] || die "--attempt needs a value"; ATTEMPT="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        *) die "unknown flag $1" ;;
    esac
done
[ -n "$RUNID" ] && [ -n "$TIER" ] && [ -n "$WORKTREE" ] || die "$USAGE"
[ -n "$BASE" ] || die "--base BRANCH is required — the handoff lists the commits since it"
case "$ISSUE" in ''|*[!0-9]*) die "issue must be a number, got '$ISSUE'" ;; esac
case "$ATTEMPT" in ''|*[!0-9]*) die "attempt must be a number, got '$ATTEMPT'" ;; esac
ESC_BACKSTOP="${ESCALATE_ROUND_BACKSTOP:-6}"
case "$ESC_BACKSTOP" in ''|*[!0-9]*) die "ESCALATE_ROUND_BACKSTOP must be a number, got '$ESC_BACKSTOP'" ;; esac
ESC_REVIEW_CAP="${ESCALATE_REVIEW_CAP:-2}"
case "$ESC_REVIEW_CAP" in ''|0|*[!0-9]*) die "ESCALATE_REVIEW_CAP must be a number of 1 or more, got '$ESC_REVIEW_CAP'" ;; esac
# An UNKNOWN tier must not reach resolve-tier.sh: it answers one with the claude-only
# FALLBACK roster (exit 0, its WARN discarded below), which reads here as "claude-backed,
# never escalated" — silently switching every signal off for that worker for the rest of
# the run, with only a reassuring note on stderr. `tier:standard` (the LABEL form) is the
# typo that does it. consult.sh refuses an unknown tier for a weaker reason than this.
case "$TIER" in trivial|standard|complex) ;; *) die "unknown tier '$TIER'" ;; esac
case "$RUNID" in .|..|*[!A-Za-z0-9._-]*) die "runid may only contain [A-Za-z0-9._-] and may not be . or .., got '$RUNID'" ;; esac
[ -d "$WORKTREE" ] || die "worktree does not exist: $WORKTREE"
command -v python3 >/dev/null 2>&1 || die "python3 not found"

RUNDIR="${CODEX_RUN_ROOT:-${HOME:-/nonexistent}/.claude/codex-runs}/$RUNID/issue-$ISSUE"

# AT THE TOP of the tier's implementer chain there is no stronger model to hand a review-cap
# to, so that one signal is suppressed there. Asked of resolve-tier.sh — the one source of
# truth for the chain — never inferred from the run dir.
INFRA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$INFRA/resolve-tier.sh" ] || die "missing infra sibling: $INFRA/resolve-tier.sh"
CHAIN="$(bash "$INFRA/resolve-tier.sh" "$TIER" 0 2>/dev/null | sed -n 's/^implementer_chain=//p' | head -1)"
case "$CHAIN" in ''|*[!0-9]*) CHAIN=1 ;; esac
AT_TOP=""; [ $((ATTEMPT + 1)) -lt "$CHAIN" ] || AT_TOP=1
# The run dir is spawn.sh's, and every read below — plus the stderr log the python block
# redirects into — assumes it exists. Say which dir is missing rather than failing later as
# a bare redirect error and a `cat` of a log that was never created.
[ -d "$RUNDIR" ] || die "no run dir for issue $ISSUE: $RUNDIR"

# TRIPWIRE (same as spawn.sh's wrapper, worker-resume.sh and consult.sh): git and gh run
# in the worker's worktree below, on every wake, while the worker may still be writing it.
# A rewritten `commondir` would also silently empty the commit list, so the handoff would
# tell the replacement that nothing landed. Refuse loudly instead.
[ -f "$INFRA/common-git-dir.sh" ] || die "missing infra sibling: $INFRA/common-git-dir.sh"
bash "$INFRA/common-git-dir.sh" --roots "$WORKTREE" >/dev/null \
    || die "containment check refused the worktree $WORKTREE — not reading it"

# The thread, ONCE. Deviation count, review rounds and an existing handoff all come from
# the same read, so they can never disagree with each other.
THREAD="$(cd "$WORKTREE" && gh issue view "$ISSUE" --json comments 2>/dev/null </dev/null)" \
    || die "could not read issue #$ISSUE's comments"
COMMITS="$(git -C "$WORKTREE" log --oneline "$BASE..HEAD" 2>/dev/null)" || COMMITS=""

export ESC_RUNDIR="$RUNDIR" ESC_THREAD="$THREAD" ESC_ATTEMPT="$ATTEMPT" ESC_COMMITS="$COMMITS" ESC_DRY="$DRY" \
       ESC_INFRA="$INFRA" ESC_AT_TOP="$AT_TOP" ESC_TAG="$RUNID/$ISSUE" \
       ESC_SESSIONS="${CODEX_SESSIONS_ROOT:-${HOME:-/nonexistent}/.codex/sessions}" \
       ESC_STALL="${ESCALATE_STALL_MINUTES:-20}" \
       ESC_REVIEW="${ESCALATE_REVIEW_MINUTES:-45}" \
       ESC_ACTIVE_TICKS="${ESCALATE_ACTIVE_TICKS:-100}" ESC_SAMPLE_S="${ESCALATE_SAMPLE_SECONDS:-60}" \
       ESC_OCC="${ESCALATE_OCCUPANCY_TOKENS:-256000}" \
       ESC_CAP="${ESCALATE_CONSULT_CAP:-2}" \
       ESC_WINDOW="${ESCALATE_RECURRENCE_WINDOW:-2}" \
       ESC_BACKSTOP="$ESC_BACKSTOP" \
       ESC_REVIEW_CAP="$ESC_REVIEW_CAP" \
       ESC_COMMENT="$RUNDIR/handoff-comment.md"

# A dry run writes only `cpu-ticks` (its samples are what arm the CPU guard) — its stderr goes to the
# caller's, and the python block skips the comment file and the mark.
ESC_ERR="$RUNDIR/escalate-stderr.log"; [ -z "$DRY" ] || ESC_ERR=/dev/stderr
REASON="$(python3 2>"$ESC_ERR" <<'PY'
import datetime, glob, json, os, re, subprocess, sys, time

rundir  = os.environ["ESC_RUNDIR"]
attempt = int(os.environ["ESC_ATTEMPT"])
stall_s = float(os.environ["ESC_STALL"]) * 60
review_s = float(os.environ["ESC_REVIEW"]) * 60
active_ticks = int(os.environ["ESC_ACTIVE_TICKS"])
sample_s = float(os.environ["ESC_SAMPLE_S"])
occ_max = int(os.environ["ESC_OCC"])
cap     = int(os.environ["ESC_CAP"])
window  = int(os.environ["ESC_WINDOW"])
backstop = int(os.environ["ESC_BACKSTOP"])
review_cap = int(os.environ["ESC_REVIEW_CAP"])
dry     = bool(os.environ.get("ESC_DRY"))
at_top  = bool(os.environ.get("ESC_AT_TOP"))

def comment_time(c):
    # ISO-8601 UTC, as `gh issue view --json comments` prints createdAt. A comment with no
    # parseable timestamp is treated as arbitrarily old — never lets a stale comment count
    # as fresh, only the reverse (fail toward excluding it, never toward trusting it).
    try:
        return datetime.datetime.strptime(
            str(c.get("createdAt") or ""), "%Y-%m-%dT%H:%M:%SZ"
        ).replace(tzinfo=datetime.timezone.utc).timestamp()
    except ValueError:
        return 0.0

def ordinal(k):
    return "%d%s" % (k, "th" if 10 <= k % 100 <= 20 else {1: "st", 2: "nd", 3: "rd"}.get(k % 10, "th"))

def read(name):
    try:
        with open(os.path.join(rundir, name), encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return None

try:
    raw_comments = json.loads(os.environ["ESC_THREAD"]).get("comments") or []
    comments = [str(c.get("body") or "") for c in raw_comments]
except Exception:
    print("error: the issue's comment listing is not the JSON gh returns", file=sys.stderr)
    sys.exit(2)
ledger = [l for l in (read("rounds") or "").splitlines() if re.match(r"\d", l)]
if backstop > 0 and len(ledger) >= backstop:
    print("backstop: %d review rounds on this issue, backstop %d — the issue loop ends here" % (len(ledger), backstop)); sys.exit(0)

# --- the worker's final status ---------------------------------------------------------
status, note = "", ""
raw = (read("last-message.txt") or "").strip()
if raw:
    try:
        r = json.loads(raw)
        status = str(r.get("status", "")).strip()
        note = " ".join(str(r.get("note", "")).split())
    except Exception:
        status = "unreadable"
code = (read("exit") or "").strip()
pid = (read("pid") or "").strip()
alive = False
if pid:
    try:
        os.kill(int(pid), 0); alive = True
    except PermissionError:
        alive = True
    except (OSError, ValueError):
        alive = False

reason = None
if code not in ("", "0"):
    reason = ("failed", "the worker exited %s" % code)
elif code == "0" and status == "failed":
    reason = ("failed", "the worker reported failed: %s" % (note or "(no reason given)"))
elif code == "" and pid and not alive:
    reason = ("failed", "the worker died with no exit code (pid %s is gone)" % pid)

if reason and reason[0] == "failed":
    try:
        why = subprocess.run(["bash", os.path.join(os.environ["ESC_INFRA"], "codex-failure.sh"), rundir],
                             capture_output=True, text=True, timeout=30).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        why = ""
    if why.startswith("quota: "):
        reason = ("quota", why[len("quota: "):])
    elif why and code not in ("", "0"):
        reason = ("failed", "%s: %s" % (reason[1], why))

# blocked infra is a missing resource, not a failure or deviation. The orchestrator
# supplies the resource or asks the user; do not signal even if a review cap is present.
if reason is None and status == "blocked":
    sys.exit(0)

# --- the thread: deviations and review rounds, THIS attempt's only ------------------------
mark_path = os.path.join(rundir, "handoff.json")
mark, rounds_mark, marked_attempt = 0, 0, None
try:
    with open(mark_path) as fh:
        m = json.load(fh)
        mark, marked_attempt = int(m.get("mark", 0)), int(m.get("attempt", -1))
        rounds_mark = int(m.get("rounds_mark", 0))
except (OSError, ValueError, TypeError):
    pass
if marked_attempt is None:
    # No **Handoff** yet: this is the CURRENT attempt's first-ever evaluation, so there is
    # no run-dir mark to trust — comments[0:] would include anything a PREVIOUS run left on
    # this same issue. Floor the window at when THIS run started instead.
    run_started = 0.0
    try:
        with open(os.path.join(rundir, ".started")) as fh:
            run_started = float(fh.read().strip())
    except (OSError, ValueError):
        pass
    if run_started:
        mark = len(comments)
        for i, c in enumerate(raw_comments):
            if comment_time(c) >= run_started:
                mark = i
                break
this_attempt = comments[mark:]
# FIRST line only (consult.sh writes it there): a **Deviation** quoting an earlier
# "**Consult 2** said..." at a line start would otherwise count as a consult and
# burn a chain position one deviation early.
consults = sum(1 for c in this_attempt if re.match(r"\*\*Consult \d+\*\*", c.lstrip()))
if reason is None:
    if status == "escalate" and note.lower().startswith("deviation:") and consults >= cap:
        reason = ("deviation-cap", "a deviation after %d consults this attempt; the cap is %d" % (consults, cap))
fires = [l.split("\t", 2) for l in (read("recurrence") or "").splitlines()]
fires = [f for f in fires if len(f) == 3 and f[0] == str(attempt)]
decided = [int(f[1]) for f in fires if f[1].isdigit()]
hm = [(int(m.group(1)), int(m.group(2)) + int(m.group(3))) for m in (re.match(r"(\d+) (\d+) high, (\d+) medium", l) for l in ledger[rounds_mark:]) if m]
decision = any(re.match(r"\*\*Consult \d+\*\*", c.lstrip()) and "**Decision**" in c for c in this_attempt)
if reason is None and decided and decision and len(hm) >= 2 and hm[-1][0] > max(decided) and hm[-1][1] >= hm[-2][1]:
    print("no-progress: review %d has %d high+medium, review %d had %d — no reduction after the planner decision" % (hm[-1][0], hm[-1][1], hm[-2][0], hm[-2][1])); sys.exit(0)
# --- recurrence: the same high/medium area in the newest W rounds of this attempt ----
# A design decision, not a stronger fixer (#116). Not an escalation: no handoff, no mark.
attempt_rounds = [int(m.group(1)) for m in (re.match(r"(\d+) ", l) for l in ledger[rounds_mark:]) if m]
# A fire USES UP its round: until the fix round it asked for lands a new review, a later
# wake on the same ledger is quiet — neither review-cap (a Handoff would kill that fix
# round) nor a second area's decide (a double spawn). Checked outside the cap gate: the
# decide itself may be the consult that reaches the cap.
spent = bool(attempt_rounds) and str(attempt_rounds[-1]) in {f[1] for f in fires}
if reason is None and window > 0 and consults < cap and not spent:
    areas = {}
    for l in (read("rounds") or "").splitlines():
        f = l.split("\t")
        if len(f) == 5 and f[0] == "finding" and f[1].isdigit() and f[2] in ("high", "medium"):
            area = re.sub(r":[0-9][0-9-]*$", "", f[4].strip()) or " ".join(f[3].split()).lower()
            if area:
                areas.setdefault(int(f[1]), []).append(area)
    newest = attempt_rounds[-window:]
    if len(newest) == window:
        fired = {f[2] for f in fires}
        recurring = [a for a in dict.fromkeys(areas.get(newest[-1], []))
                     if a not in fired and all(a in areas.get(r, []) for r in newest[:-1])]
        if recurring:
            # ONE decide covers the round, so EVERY recurring area is recorded as fired:
            # a second area left unrecorded would fire its own decide next round.
            if not dry:
                with open(os.path.join(rundir, "recurrence"), "a", encoding="utf-8") as fh:
                    for area in recurring:
                        fh.write("%d\t%d\t%s\n" % (attempt, newest[-1], area))
            print("recurrence: %s" % recurring[0])
            sys.exit(0)
if reason is None and not spent and not at_top:
    rounds = []
    for l in ledger[rounds_mark:]:
        m = re.match(r"(\d+) (\d+) high, (\d+) medium", l)
        if m:
            rounds.append(tuple(int(x) for x in m.groups()))
    if len(rounds) >= review_cap:
        n, h, med = rounds[-1]          # the NEWEST, not the highest number
        if h > 0 or med > 0:
            reason = ("review-cap", "review %d (%s this attempt) still has %d high, %d medium" % (n, ordinal(len(rounds)), h, med))

# --- the rollout: live context occupancy ------------------------------------------------
# The marker holds the stall signal off only for as long as a review may reasonably run:
# past the stall window a wedged `claude -p` reviewer is a stall like any other (the
# marker has no other bound, and a hung review would otherwise be invisible forever).
# ITS OWN BUDGET, not the stall window: `claude -p` spawning my-review may run the
# project's done-check, and 20 minutes is not generous for that (this repo already budgets
# 10 minutes for a single opus PLAN pass — SKILL.md). Borrowing stall_s made a slow but
# healthy review indistinguishable from a stall, and the orchestrator's response to a stall
# is a group kill — which takes the in-flight reviewer, and the build it was reviewing,
# down with it.
try:
    reviewing = time.time() - os.stat(os.path.join(rundir, "reviewing")).st_mtime < review_s
except OSError:
    reviewing = False
running = code == "" and alive and not reviewing
backend = (read("backend") or "codex").strip()
def events():
    for line in (read("events.jsonl") or "").splitlines():
        try:
            e = json.loads(line)
        except Exception:
            continue
        if isinstance(e, dict):
            yield e
if reason is None and (running or status == "escalate") and backend == "claude":
    last = None
    for e in events():
        u = (e.get("message") or {}).get("usage") if e.get("type") == "assistant" else None
        if isinstance(u, dict):
            last = sum(int(u.get(k, 0) or 0) for k in
                       ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
    if last is not None and last >= occ_max:
        reason = ("occupancy", "context at %d tokens, threshold %d" % (last, occ_max))
elif reason is None and (running or status == "escalate"):
    ev = read("events.jsonl") or ""
    m = re.search(r'"thread_id"\s*:\s*"([^"]+)"', ev)
    if m:
        last = None
        for path in glob.glob(os.path.join(os.environ["ESC_SESSIONS"], "**", "rollout-*-%s.jsonl" % m.group(1)), recursive=True):
            try:
                with open(path, encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        if '"token_count"' not in line:
                            continue
                        try:
                            info = (json.loads(line).get("payload") or {}).get("info") or {}
                        except Exception:
                            continue
                        u = info.get("last_token_usage") or {}
                        if u:
                            last = int(u.get("input_tokens", 0) or 0) + int(u.get("cache_write_input_tokens", 0) or 0)
            except OSError:
                pass
        if last is not None and last >= occ_max:
            reason = ("occupancy", "context at %d tokens, threshold %d" % (last, occ_max))

# --- stall: alive, not finished, event log untouched ------------------------------------
def tree_ticks(root):
    """CPU ticks (user+system, reaped children included) per process, keyed "pid:starttime", of
    `root` and everything under it, plus every process tagged with this worker's ORCH_WORKER
    (spawn.sh) and its descendants: a suite started with `setsid nohup` leaves the tree but keeps
    the tag. reap.sh --list owns which tagged processes are the worker's (it leaves out shared
    daemons like sccache)."""
    try:
        out = subprocess.run(["bash", os.path.join(os.environ["ESC_INFRA"], "reap.sh"), "--list",
                              os.environ["ESC_TAG"]], capture_output=True, text=True, timeout=30).stdout
        tagged = [int(x) for x in out.split()]
    except (OSError, ValueError, subprocess.SubprocessError):
        tagged = []
    ppid, ticks = {}, {}
    for d in glob.glob("/proc/[0-9]*"):
        try:
            with open(d + "/stat") as fh:
                f = fh.read()
            rest = f[f.rindex(")") + 2:].split()
            n = int(d.rsplit("/", 1)[1])
            ppid[n], ticks[n] = int(rest[1]), ("%d:%s" % (n, rest[19]), sum(int(x) for x in rest[11:15]))
        except (OSError, ValueError, IndexError):
            continue
    seen, todo = set(), [root] + tagged
    while todo:
        n = todo.pop()
        if n in seen:
            continue
        seen.add(n)
        todo += [c for c, p in ppid.items() if p == n]
    return dict(ticks[n] for n in seen if n in ticks)

# A long test or recording run writes nothing to the event log for minutes (one tool call).
# That is work, not a stall: the worker's processes are still burning CPU.
#
# `cpu-ticks` holds two samples, "epoch pid:start=ticks ..." per line: the previous one and the
# newest. A call compares against the newest sample that is at least ESC_SAMPLE_S old (else the
# one before it), and takes a new sample only when the newest is that old. Busy = the sum of each
# process's OWN increase since the reference (a process new since then counts from zero): a
# process that exited in between drops out instead of subtracting its lifetime CPU from the rest.
# handle-report.sh scans with a DRY run and then repeats the call for real seconds later; both
# must judge against the same earlier sample, so a dry run records samples too (an observation,
# not a decision mark). A wedged process (no CPU) still stalls. A file left in an older format
# holds the stall off for one call, until this call's sample can serve as the reference.
busy = False
if reason is None and running and pid.isdigit():
    now_t, now = time.time(), tree_ticks(int(pid))
    raw, samples = (read("cpu-ticks") or "").splitlines(), []
    for line in raw:
        try:
            ts, *procs = line.split()
            samples.append((float(ts), {k: int(v) for k, v in (p.split("=") for p in procs)}))
        except ValueError:
            pass
    samples = samples[-2:]
    if samples:
        newest_old = now_t - samples[-1][0] >= sample_s
        ref = samples[-1] if newest_old or len(samples) < 2 else samples[-2]
        busy = sum(max(0, t - ref[1].get(k, 0)) for k, t in now.items()) >= active_ticks
    elif raw:
        busy = True
    if not samples or now_t - samples[-1][0] >= sample_s:
        samples = samples[-1:] + [(now_t, now)]
        with open(os.path.join(rundir, "cpu-ticks"), "w") as fh:
            fh.write("".join("%.0f %s\n" % (ts, " ".join("%s=%d" % kv for kv in procs.items()))
                             for ts, procs in samples))

if reason is None and running and not busy:
    try:
        age = time.time() - os.stat(os.path.join(rundir, "events.jsonl")).st_mtime
    except OSError:
        age = None
    if age is not None and age >= stall_s:
        reason = ("stall", "no event-log activity for %d minutes while pid %s is alive" % (int(age // 60), pid))

if reason is None:
    sys.exit(0)

# --- the mechanical handoff -------------------------------------------------------------
already = marked_attempt == attempt
tail = []
for e in list(events())[-40:]:
    if e.get("type") == "item.completed":                          # codex
        it = e.get("item") or {}
        what = it.get("command") or it.get("text") or it.get("path") or ""
        tail.append("- %s: %s" % (it.get("type", "?"), " ".join(str(what).split())[:120]))
    elif e.get("type") == "assistant":                             # claude
        for c in (e.get("message") or {}).get("content") or []:
            if not isinstance(c, dict):
                continue
            if c.get("type") == "tool_use":
                inp = c.get("input") or {}
                what = inp.get("command") or inp.get("file_path") or inp.get("pattern") or ""
                tail.append("- %s: %s" % (c.get("name", "tool"), " ".join(str(what).split())[:120]))
            elif c.get("type") == "text":
                tail.append("- text: %s" % " ".join(str(c.get("text", "")).split())[:120])
tail = tail[-3:]
commits = os.environ["ESC_COMMITS"].strip()
body = "**Handoff** — attempt %d replaced: %s: %s\n\n" % (attempt, reason[0], reason[1])
body += "Commits on the branch since base:\n%s\n\n" % ("\n".join("- " + l for l in commits.splitlines()) if commits else "- (none)")
body += "Last activity (event log):\n%s\n" % ("\n".join(tail) if tail else "- (none recorded)")
if not dry and not already:
    with open(os.environ["ESC_COMMENT"], "w", encoding="utf-8") as fh:
        fh.write(body)
    # The mark: everything on the thread up to and including the handoff about to be posted
    # belongs to the attempt being replaced. Recorded BEFORE the post so a failed post still
    # scopes the next attempt correctly (an off-by-one here only ever hides one comment).
    with open(mark_path, "w") as fh:
        json.dump({"attempt": attempt, "mark": len(comments) + 1, "rounds_mark": len(ledger)}, fh)
print("%s: %s" % reason)
if not dry:
    print("POSTED" if already else "POST", file=sys.stderr)
PY
)"
RC=$?
[ "$RC" -eq 0 ] || { [ -n "$DRY" ] || cat "$RUNDIR/escalate-stderr.log" >&2; exit 1; }
[ -n "$REASON" ] || exit 0

if [ -z "$DRY" ] && grep -qx POST "$RUNDIR/escalate-stderr.log"; then
    ( cd "$WORKTREE" && gh issue comment "$ISSUE" --body-file "$RUNDIR/handoff-comment.md" ) \
        >/dev/null 2>>"$RUNDIR/escalate-stderr.log" </dev/null \
        || echo "warning: could not post the **Handoff** comment on #$ISSUE (the reason still stands)" >&2
fi
printf '%s\n' "$REASON"
