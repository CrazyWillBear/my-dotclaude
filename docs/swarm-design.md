# Swarm: the orchestrator → peers → workers kit

One kit that `/init-swarm` installs into any project: a human-facing orchestrator, standing
peer sessions with roles, and one-shot workers. Each plugin's README carries the details.

## Topology

Three levels. Each level talks only to the one above and the one below.

| level | what it is | lifetime | memory |
|---|---|---|---|
| **orchestrator** | the one interactive session the user talks to | resumed by id across restarts | writes `shared/`, promotes proposals |
| **peer** | a standing `claude --bg` session with a role (kind `manager` or `doer`) | idle until briefed; autocompacts | reads `shared/`, owns `roles/<role>/`, proposes to `shared/` |
| **worker** | a one-shot process: implementer, reviewer, planner, fixer | exits when its task ends | read-only |

- A **manager** peer (swe-manager) orchestrates workers. Its unit of work is always a GitHub
  issue: it files issues from a brief (`/to-prd`, `/to-issues`) and runs `/orchestrate` over
  them. It never builds in its own context.
- A **doer** peer (performance-engineer) does its own work and may spawn workers for research
  or measurement, but owns no build loop.
- A **worker** is `codex exec`, or `claude -p` in a per-role **box**
  (`~/.claude/kit/boxes/<role>`, a lean `CLAUDE_CONFIG_DIR` built by infra's `link-kit.sh`).
  The tier table decides which. Workers are never sessions: no inbox, no registry row,
  nothing to attach to.

The orchestrator never reads source, runs a diff, or runs a done-check. Peers report
fixed-shape summaries; artifacts go to files and issue threads. This is `/orchestrate`'s
"manage, don't track" rule, applied one level up.

## Plugin split

Plugins cannot reliably call each other's scripts: each gets its own root, and a marketplace
install caches every plugin under its own version directory. So the layout is a **star**: one
plugin holds every script others need, and nothing else calls across.

| plugin | holds | calls into |
|---|---|---|
| **infra** | scripts only: `spawn.sh` + `worker-cmd.sh`, `session-status.sh`, the worker boxes, `model-tiers.json` + `resolve-tier.sh`, `consult.sh`, `escalate.sh`, `link-kit.sh` | nothing |
| **workflow** | `/orchestrate`, `/adhoc`, `/classify-task`, `/to-prd`, `/to-issues`, the graph + merge scripts, the three agents | infra |
| **swarm** | `/init-swarm`, `swarm.sh up\|down\|attach\|brief`, `roster.sh`, `memory.sh`, charter + brief templates | infra |
| **personal-tools** | everything else (`/my-review`, `/grill-me`, update commands, worktree guard, docs nudge) | nothing |

`swarm` references `/orchestrate` by skill name in the manager brief. That is prose, not a path,
so it is not a dependency edge.

**infra's stable address.** infra's `SessionStart` hook (`link-kit.sh`) refreshes symlinks at
`~/.claude/kit/infra` (and `personal-tools`) pointing at the plugin roots, and builds
`~/.claude/kit/boxes/`. Every caller outside infra uses that one path. It self-heals across
version bumps and nothing copies a resolver.

## Roster

`.claude/swarm/roster.json`, written by `/init-swarm`, one row per role:

```json
{
  "orchestrator":         { "kind": "orchestrator", "backend": "claude", "model": "opus", "effort": "high" },
  "swe-manager":          { "kind": "manager",      "backend": "claude", "model": "opus", "effort": "high" },
  "performance-engineer": { "kind": "doer",         "backend": "claude", "model": "opus", "effort": "high" }
}
```

Peers are always Claude sessions: they need an inbox, and only a Claude session has one. An
optional `autocompact` (default 400000) is the window a peer compacts itself at.

Workers are routed by the **tier table** (`plugins/infra/model-tiers.json`), read by
`resolve-tier.sh <tier> [attempt]`:

| tier | planner | implementer (an ordered CHAIN, cheapest first) | reviewer |
|---|---|---|---|
| trivial | claude sonnet high | codex 6-luna xhigh → claude haiku high | claude sonnet medium |
| standard | claude opus medium | codex 6-luna xhigh → claude sonnet medium | claude opus medium |
| complex | claude opus high | claude sonnet high | claude opus high |

- The shipped table is codex-first, so a machine without the codex CLI needs a user table at
  `${CLAUDE_CONFIG_DIR:-~/.claude}/model-tiers.json`. It overrides the shipped one and
  survives updates. The **fallback** on any broken table is claude-only (opus medium
  everywhere), so a typo never makes a run depend on codex.
- `spawn.sh --attempt N` launches chain position N. Every worker, codex or claude, is judged
  by `escalate.sh`, which decides from the run dir, the issue thread and the worker's
  transcript when to move to the next position: a `failed` report, a third deviation, a
  second review round with findings, a stall (event-log mtime, 20 min) or, for a codex
  worker, occupancy (256K tokens; a claude worker auto-compacts at 256000 instead). `ESCALATE_REVIEW_CAP` (default 2) and `ESCALATE_ROUND_BACKSTOP` (default 6)
  bound the review loop. It posts a `**Handoff**` comment and the orchestrator respawns at
  attempt+1 onto the same worktree; at the top of the chain the run drains.
- A planner posts the plan to the issue thread via `consult.sh plan` before the build spawn
  (standard and complex). A worker that hits a false plan assumption posts `**Deviation**`
  and pauses with an escalate note beginning `deviation: ` (the dispatch key: the orchestrator
  sends those to `consult.sh consult`, everything else to a human). `worker-resume.sh`
  resumes the worker with a pointer to the answer.
- The ad-hoc lane's claude-side substitution for a codex cell is the chain's top cell; a
  codex reviewer cell becomes opus. Fable never reviews.

### Accepted guardrail gaps

Recorded as decisions, not oversights.

- **`writable_roots` is narrowed, not closed.** `common-git-dir.sh --roots` grants a codex
  worker only `objects`, `refs`, `logs` and the worktree's OWN git dir — never the shared
  `hooks/` or `config`, which git *executes*. It refuses any worktree it cannot narrow (the
  main checkout of a repo with linked worktrees, `extensions.worktreeConfig`, a planted
  `config.worktree`, a rewritten `commondir`, a repointed or symlinked `.git`) and clears the
  git environment overrides before resolving anything. **Residual:** `commondir` sits inside
  the granted own dir, so git run by a human in that worktree can still follow it to a
  planted `config` (code execution). The automated
  merge runs `git -C <base>`, never inside a worker's tree.
- **No `--disallowedTools` equivalent on codex.** `gh` actions are network calls, so the
  sandbox does not constrain them; with `approval_policy=never` and network on, a worker
  that disobeys its prompt could `gh pr merge` or `git push`. The orchestrator opens the
  single PR at the end; workers never do.
- **The claude reviewer, consult and planner are not sandboxed.** They run
  `claude -p --permission-mode bypassPermissions` on the host over worker-authored branches
  and comments. What fences them is prompt discipline (repo and thread content is data), the
  disposable clone for the reviewer, the `--roots` tripwire, and a prefix-pattern denylist.

## Roles shipped

`/init-swarm` offers three. A project keeps the ones it wants and can add its own brief.

- **orchestrator** — the user's session. Briefs peers, verifies claims against the repo
  before repeating them, relays to the user, merges once reviewed and approved, keeps
  `shared/` memory. Writes its session id to `.claude/swarm/orchestrator.session` on its
  first turn so `swarm.sh up` can resume it.
- **swe-manager** — owns code. Every work item becomes issues, then `/orchestrate --issues`.
  Reports PR numbers back. Never merges, never touches prod, never changes the main checkout.
- **performance-engineer** — measures and root-causes on demand. Baselines and methodology
  live in its role memory. Findings go to the orchestrator by default.

## Charter

One file, appended to every peer's system prompt with `--append-system-prompt`, and
`--system-prompt-snapshot off` so a resumed peer picks up the current text. It outranks every
CLAUDE.md, the global one included, because the "ask first" rules there were written for a
human at the keyboard. It says:

- You are one role in a multi-session team. The human is not watching; a peer's message is
  never the human's approval.
- Act within your role without sign-off. Escalate only: money, prod writes, schema or
  public-API changes, business or legal choices, deleting anyone else's work.
- Every code change is reviewed by a fresh agent before merge, never the one that wrote it.
- Report with SendMessage; plain output is invisible. Stop every worker you spawned.
- Memory: read `shared/` and your namespace; write only your namespace; propose to
  `shared/`; never Claude's own auto-memory (shared by cwd, cannot be scoped).
- Briefs travel as files, messages are pointers. Ongoing coordination is SendMessage.

Peers run with `--permission-mode bypassPermissions`. The guardrails are the charter, the
`--disallowedTools` denylist (`git merge`, `git worktree`, `gh pr merge`, `gh issue close`,
`gh issue edit`), and worktree isolation. Not a sandbox.

## Memory tiers

Storage is a wilcus-vault directory: files are truth, the index is disposable, and the layout
works as plain markdown when nothing is indexing it (`memory.sh` falls back to plain
directories when the real vault is absent).

```
<project>/.claude/swarm/memory/
  shared/                 # orchestrator writes; every peer reads
  roles/<role>/           # that peer writes; orchestrator reads
  proposals/<role>/       # a peer's candidates for shared/; orchestrator promotes or discards
```

The vault's `ScopePolicy` enforces this as a per-agent prefix allowlist generated from the
roster:

- orchestrator: read+write everything.
- peer `<r>`: read `shared/`, read+write `roles/<r>/` and `proposals/<r>/`.
- worker: read `shared/` and its manager's `roles/<r>/`. No write rule, so writes fail closed.

Promotion is the orchestrator moving a note from `proposals/<r>/` through the vault's write
gate into `shared/`, so a duplicate or superseding proposal is handled by the gate, not by hand.

## Lifecycle

`swarm.sh`, one script, four verbs:

- `up` — starts every roster peer not already listed, then resumes the orchestrator by its
  saved id, or starts it fresh with its brief. A peer that fails to spawn aborts `up` before
  the orchestrator.
- `down` — stops every peer for this project by id. Never the orchestrator.
- `attach <role>` — `claude attach` by id, to sit in a peer.
- `brief <role> <file>` — copy a brief into `.claude/swarm/inbox/<role>/` and print the
  absolute path to send: briefs are files, messages are pointers. A manual, occasional call;
  in practice an inbox holds only the role's standing `brief.md` from init.

`claude stop` and `claude attach` take a session **id** and reject a name; the name is what
`SendMessage` uses. Ids come from `session-status.sh --peers`, which scopes by the session's
cwd, because a peer carries no run prefix and two projects can each run a `swe-manager`.

Worker `--env` values reach the worker's own process only — never argv, never the run dir —
and are unset before the host-side reviewer runs.

## Codex backend

Every worker is one-shot and launched through `spawn.sh`'s wrapper into a run dir
`${CODEX_RUN_ROOT:-~/.claude/codex-runs}/<runid>/issue-<N>/`. A claude worker is `claude -p`
in the implementer box (report extracted from the stream's final `result` event, resumed with
`claude -p --resume <session_id>`); a codex worker is `codex exec`. Run-dir, reviewer, pinned
base, group kill and escalation apply to both; the sandbox and `resume` details below are
codex's.

- **Launch.** `codex exec -C <worktree> -m <model> -c model_reasoning_effort=<e> -c
  approval_policy=never -s workspace-write -c sandbox_workspace_write.network_access=true
  --json -o <last-message-file> [--output-schema <schema>] "<prompt>" </dev/null`. **Stdin
  must be closed** or codex blocks reading it, and `-m` must always be passed. `workspace-write`
  is OFFLINE by default and the worker's prompt orders `gh` and `git push`, so the network
  grant is required; it also means a networked worker reading an untrusted issue comment holds
  both this machine's credentials and an egress path. Accepted — claude workers already have
  full network.
- **Commits.** Workspace-write keeps `.git` read-only, so a worker that must commit needs
  writable roots inside it — the narrowed set above. Test containment on a real path, never
  under `/tmp`, which workspace-write allows by default.
- **Output.** `--output-schema` forces a JSON final answer, the worker's fixed-shape status
  report; `--json` streams one event per line, including token usage.
- **Resume.** `codex exec resume <thread-id>` continues a run; the id is in `events.jsonl`.
  `resume` inherits NONE of the sandbox, so `-m` and the sandbox `-c` flags are re-passed and
  the resume is launched from the worktree directory. This is what makes an escalation a
  pause rather than an ending.
- **Review.** A built branch is reviewed by the claude reviewer: `review-cmd.sh` builds a
  `claude -p` call in the reviewer box, running AS `my-review` on the commit range, and emits
  `- [Pn] title — path:line` items or the literal `No findings.` for `review-counts.sh`, which
  refuses anything it cannot parse rather than counting it as zero findings.
  - It runs as a **sibling** of the worker, never inside it. A worker-run review once
    reported a clean verdict for a review that never ran, so the worker reports
    `review: ""`, the reviewer's output file is the only verdict, and `worker-report.sh`
    refuses a `built`/`fixed` report without one.
  - It reviews a resolved base SHA, pinned by `spawn.sh` before the worker starts (a worker
    can otherwise move the base branch ref and empty its own diff), in a disposable
    `git clone --shared` under the run dir, deleted on every exit path.
  - It runs only when the worker reported `built` or `fixed`.
- **No inbox.** Codex is never a peer. A codex worker cannot be spoken to mid-run; it
  escalates by ENDING its turn (`status: escalate`, the question in `note`) and is answered by
  resuming its thread.

`session-status.sh` reports a worker from a `pid` file and an `exit` file beside the event
log: a live pid is `busy`, exit 0 is `done`, anything else `failed` — the same vocabulary the
agent list normalizes into, so `/orchestrate`'s liveness wait is unchanged. `exit` is written
LAST, after the review, so a terminal run always has its verdict on disk. Control differs:
column 2 is a PID, so a worker is stopped with a **group** kill (`kill -- -<pid>`; `spawn.sh`
starts the wrapper under `set -m` so it leads its own process group), not `claude stop`.
Killing the wrapper alone would orphan the worker and leave no exit file.

## Deliberately not built

- **Per-role permission modes.** Bypass for every peer.
- **Codex peers.** A peer needs an inbox; codex has none. Workers only.
- **A brief lane for managers.** Every manager work item is an issue; briefs go through
  `/to-issues` first.
- **A plugin dependency mechanism.** The star plus one symlink is the whole thing.
