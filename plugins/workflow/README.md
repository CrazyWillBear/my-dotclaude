# workflow

**`/orchestrate`** — the **standing dispatcher**, versioned here with the rest of my setup. It
routes work by **shape**: one explicit unit of work goes to **`/adhoc`** (a one-issue run in the background), an
issue graph or PRD runs **one tier module per issue** in its own worktree, and anything ambiguous
is discussed rather than built. Design: [`docs/tier-modules.md`](../../docs/tier-modules.md).

**`/to-prd`** and **`/to-issues`** are the manager's front half: `/to-prd` captures a thoroughly discussed idea
as a decision-record PRD issue, and `/to-issues` slices a PRD (or a spec, or the current discussion) into the
tiered, dependency-ordered `ready-for-agent` issues `/orchestrate` then builds.

```
plugins/workflow/
├── .claude-plugin/plugin.json        # manifest
├── skills/
│   ├── orchestrate/SKILL.md          # /orchestrate — the dispatcher and the session lane's runbook
│   ├── adhoc/SKILL.md                # /adhoc — one explicit unit of work as a one-issue run
│   ├── classify-task/SKILL.md        # /classify-task — tier a task (trivial | standard | complex)
│   ├── to-prd/SKILL.md               # /to-prd — write a PRD, file it as a labeled GitHub issue
│   └── to-issues/SKILL.md            # /to-issues <#> — slice a PRD into vertical-slice issues, tiered for /orchestrate
├── agents/
│   ├── implementer.md                # subagent builder for a session orchestrating by hand — one task in one worktree
│   ├── merger.md                     # sonnet, medium effort — resolves the fold's conflicted remainder
│   └── planner.md                    # subagent planner for the same — the plan contract
├── scripts/
│   ├── launch.sh                     # start a session-lane run: checks, allowlist, graph, tiers, orchestration worktree, run.env
│   ├── drive.sh                      # /adhoc's driver: handle-report.sh --wait until the session is needed, then end-run.sh
│   ├── admit.sh                      # admit an issue (worktree, provision, start its module) or fill free slots from ready.sh
│   ├── run-issue.sh                  # the tier module: plan, build, review, fix for ONE issue; writes one status
│   ├── handle-report.sh              # wait for the next module status and act on it by table; --merging / --merged / --answer / --resource / --hold / --retry / --recheck / --max / --detach
│   ├── post-check.sh                 # the repo's post-fold.sh, detached: outlasts any Bash call, leaves its verdict in the run dir
│   ├── wrap-up.sh                    # the final review's hook: past 8 minutes, tells it once to finish
│   ├── stop-guard.sh                 # Stop hook: the run's session cannot end its turn while only it can move the run on
│   ├── end-run.sh                    # integration review (not --adhoc), preview, push, one PR with Closes #N, cleanup
│   ├── run-env.sh                    # sourced by the scripts above: run.env, paths, start_module
│   ├── ready.sh                      # which scoped issues are READY right now, + the empty-set classification
│   ├── refresh-blockers.sh           # re-read open blockers' states into the frozen graph
│   ├── run-log.sh                    # append-only run log: scope · admitted · merged · held · released · escalated · integration-review
│   ├── run-stats.sh                  # read-only per-tier summary of the telemetry run-issue.sh appends
│   ├── follow-up.sh                  # the end-of-run integration review → one follow-up issue
│   ├── merge-fold.sh                 # deterministic model-free merge fold; refuses when the base is behind its upstream
│   ├── with-env.sh                   # run a command with issues' provisioned env (the merger's done-check)
│   ├── prd-children.sh               # resolve a PRD's child slices (launch.sh's scope and open-child count)
│   └── scope-graph.sh                # fetch the whole issue graph at launch (bodies, comments, tiers, blockers, mock-debt)
├── tests/                            # one bash test per script + one per skill and agent
└── README.md                         # this file
```

The boxes, the reviewer argv and the review counts live in the [`infra`](../infra/README.md)
plugin. Workflow takes infra from its own install's sibling (else the `~/.claude/kit/infra` link),
and a run pins that path in `run.env` at launch, so a session relinking the shared kit mid-run
cannot swap a live run's scripts.

## The ad-hoc lane

`/adhoc` is a one-issue run. The skill files (or reuses) the issue, runs `launch.sh --issues <N>`
and starts `drive.sh` in the background, so the session stays free and several runs can go at once.
`drive.sh` repeats `handle-report.sh --wait` until something needs the session (a question, a failed
post-fold check, a held issue), then exits, which wakes it; once the issue has merged it runs
`end-run.sh --adhoc`: no integration review, one PR, and the run's worktree removed once that PR is
up (no session is inside it, so the driver locks it against the session-start cleanup). One driver per
run (a lock in the run dir); the Stop hook lets the turn end while it lives and asks for a restart
when it has died with work left.

## The session lane

`SKILL.md` is a **runbook over scripts**: the model runs them, relays what they print for a human,
and acts on three kinds of line. Every decision is a script's, with a real test.

1. **`launch.sh`** — dependency checks (kit links, worker boxes, CLIs), the **explicit allowlist**
   (`--issues`, or `--prd N`'s open `ready-for-agent` children via `prd-children.sh`), the graph
   fetched **once** (`scope-graph.sh`), tiers from `tier:*` labels (missing → `missing-tier:`, the
   skill backfills with `/classify-task` and reruns), the launch fetch check (`merge-fold.sh`), the
   orchestration worktree `orchestrate-<runid>`, and `run.env` for every later script.
2. **`admit.sh --next`** — `ready.sh` over the frozen graph, minus what is merged, held or in flight
   (all from `run-log.sh`); the lowest ready issues fill `--max` (default 6) slots: a worktree off
   the orchestration branch, then `run-issue.sh` detached at the issue's tier. Blocker states are
   re-read live first: a blocker that closes mid-run has its code on the base branch, not the run
   branch, so its dependents are NOT admitted in this run (`note: blocker #B closed after launch`);
   they wait for a relaunch after this run's PR is merged and the base branch pulled (a relaunch
   before that would rebuild this run's still-open slices). The run never merges the
   base into the run branch. A repo may ship `.orchestrate/provision.sh` (run by `admit.sh` before the module
   starts: `<runid> <issue> <worktree>` in, `NAME=VALUE` lines out, stored as that issue's env)
   and `.orchestrate/teardown.sh` (same args, run per issue by `end-run.sh` with that issue's env
   exported); both are read from the launch commit, never a worktree. A third,
   `.orchestrate/post-fold.sh`, runs in the orchestration worktree after every clean fold (args
   `<runid> <issue> <worktree>`, no provisioned env). **It must run the project's full check, or CI must
   run it on the run's PR**: having this hook tells builders to run only the tests their change touches (an issue with provisioned env still
   runs them all). It runs detached (`post-check.sh`), so it may
   take longer than any Bash call: one that ends inside the fold's call reports at once, a slower one
   is `checking` until a `--wait` picks up its verdict. Until it passes, nothing else is folded or
   admitted. Non-zero hands the already-committed merge to the merger. No verdict (still running after
   `POSTFOLD_TIMEOUT`, default 1800 s, killed, or died twice) is `unchecked`: the human's call,
   `--recheck` or `--hold`. Giving an issue up while its merge has not passed (`--hold`, `end-run.sh`)
   takes the merge off the run branch. Whatever that or a restart would discard (commits, uncommitted files) is kept on `prev/unchecked-N-<runid>`. `provision.sh`'s stdout is reserved for
   `NAME=VALUE` lines.
3. **`run-issue.sh`** — the tier module. It builds (standard and complex plan first, in the
   same session), has an independent reviewer check the branch, and runs fix rounds in fresh sessions, then writes
   **one status**: `done`, `escalate <reason>` (two review passes still carrying findings, a
   failed build, a stall, or nothing committed), `needs-human <question>`, or `failed <why>`.
   Implementers: trivial haiku, standard sonnet, complex opus.
4. **`handle-report.sh --wait`** — acts on the first module that has exited, by table: `done` →
   fold it in; `escalate` → the next tier on the same branch (standard → complex asks you first:
   `--answer N yes`, or `--hold N`; past complex: held); `needs-human`
   → printed for the human, then `--answer` resumes the module; `failed` → held. A merge
   conflict goes to the `merger` agent. Then `admit.sh --next` refills the slot.
5. **`end-run.sh`** — under the run lock, stops every live module first, then the integration review, the end-merge preview, a push and **one PR** into the
   launch branch with `Closes #N` per merged slice, then cleanup (teardown hook, env files, and the
   worker worktrees and branches whose work is already on the run branch).

**The session cannot walk away.** Nothing wakes it when a worker finishes, so `stop-guard.sh`
(a Stop hook) refuses to end the turn while there is a module to wait for, a running post-fold check,
a conflict or queued fold with no merger at work, or a pick `admit.sh` deferred, and hands the session the `--wait`
command. It acts only for the session that `launch.sh` or the last `--wait` recorded in the run
dir's `owner` file, and lets the turn end when everything left is waiting on a person, a merger
runs in the background, nothing is left, the run ended or `--detach` dropped it, or the hook itself
failed. Claude Code overrides a Stop hook after 8 blocks in a row; a tool call resets
the count, so waiting for hours is fine.

**A worker is a process, not a session.** Every call is `claude -p` in a per-role **box**
(`~/.claude/kit/boxes/<role>`: the role's `CLAUDE.md` plus the user's global one, ponytail for the
implementer, and none of the user's other plugins, skills, memory or MCP servers). The module's run dir holds each role's event stream, the review ledger
and the status. Each fix round is a fresh implementer session given the review's findings.

**The issue thread is the bus.** The module posts the `**Plan**`, each `**Review round**`, a
`**Handoff**` on escalation and a `**Built**` comment on `done`; dependents receive their
blockers' Built comments. **Findings never pass through the orchestrator.** **Brevity is a
correctness property**: every later run reads every comment.

**Recovery.** Workers **commit after every green sub-step**, which caps the loss from a kill at one
sub-step. An escalated tier starts on the same branch and keeps every commit.

**Telemetry.** On `done` or `failed`, `run-issue.sh` appends one JSON line to
`~/.claude/orchestrate-stats.jsonl` (cost, tokens, peak context, review rounds, escalations per
issue). `run-stats.sh [--repo R] [--since D] [--prd N]` summarises it per tier.

`/orchestrate` **hard-depends** on the `personal-tools` `my-review` agent, which owns the
`mock-debt` filing from its central-mechanism audit. The loop never merges the PR and never closes an
issue: the slices close when you merge it.

## Design notes

- **Why the main thread.** The loop relays human questions, spawns the merger, and enters and
  leaves the orchestration worktree — all things a subagent cannot do for the user. It moved off the
  Workflow tool, which has no way to wait on or talk to a running worker.
- **Why scripts, not prose.** A model doing a topological sweep, counting rounds or remembering an
  attempt number across turns hallucinates (#77's 1.84M-token loop rebuilt the same issues). Prose
  can only be grep-tested; a script gets fixtures.
- **Why boxed one-shot workers.** A full user config costs a worker ~44k tokens before it reads its
  task (hundreds of MCP tools, every plugin skill, memory); a box carries only the rules a worker
  needs. One-shot processes also leave no registry rows (one machine had 394
  finished `orch-*` sessions).
- **Why one status file.** A module that pauses on a question exits and is resumed with the
  answer, so nothing waits alive, and the orchestrator reads one line per issue instead of a
  state machine.
- **Why the allowlist is frozen.** A repo-wide `ready-for-agent` query once built an unrelated issue
  into a PRD's branch (#77). Nothing the run files is built by the run.
- **Why a fold, then a merger.** `git merge-tree` decides conflict-freeness for free; only the
  conflicted remainder needs a model, and conflict-freeness is relative to the accumulating base.
- **Why one PR, and `Closes #N`.** In-run merges are automatic (gating them deadlocks the run); the
  end merge is a human decision. Closing on merge keeps every irreversible GitHub write on the
  user's side of that decision.

## Long runs

`launch.sh` prints a stderr tip to run `/autocompact 150000` when `~/.claude/settings.json`'s
`autoCompactWindow` is above 150000, so the orchestrator compacts early and keeps looping. The
run log (`run-log.sh`) lives under `~/.claude/handoffs/<key>/` — a legacy directory name, kept
on purpose.

## Conventions

- **Labels:** `prd` (PRD tracking issue), `ready-for-agent` (orchestrate-eligible), `hitl`
  (needs a human, skipped by the loop), `review-fix` (a follow-up from `my-review` findings; also
  `ready-for-agent`), `tier:trivial` / `tier:standard` / `tier:complex` (the issue's complexity
  tier — set by `/to-issues` at slice time, backfilled by `/orchestrate` at launch, and the sole
  input to model routing), `mock-debt` (central mechanism mocked; the open set is the ledger) and
  `e2e-gate` (the final slice; held while any `mock-debt` is open).
- **Dependencies:** each issue body ends with a `## Blocked by` section listing bare `#N`
  refs (one per line) or the literal `None - can start immediately`. An issue is *ready*
  iff every blocker is **closed**. A `#N` in prose is **not** a blocker — only a bare ref on its
  own line inside that section counts (`scripts/scope-graph.sh` owns the parse).

Adding a script or agent is just dropping a file in, then running **`/reload-plugins`** so it
registers.
