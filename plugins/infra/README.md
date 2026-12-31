# infra

Scripts-only shared layer: the worker boxes and the review plumbing that `workflow`'s tier
module (`run-issue.sh`) calls. Infra calls into nothing. Design: [`docs/tier-modules.md`](../../docs/tier-modules.md).

```
plugins/infra/
├── .claude-plugin/plugin.json   # manifest
├── hooks/hooks.json             # SessionStart → scripts/link-kit.sh
├── boxes/
│   ├── implementer/CLAUDE.md    # the implementer contract
│   ├── planner/CLAUDE.md        # read-only, one-shot: writes the **Plan**
│   └── reviewer/CLAUDE.md       # read-only, one-shot: runs as my-review
├── scripts/
│   ├── link-kit.sh              # SessionStart: the kit links and the boxes
│   ├── review-cmd.sh            # the independent reviewer's argv
│   ├── review-counts.sh         # a review's verdict → counts, or ledger lines
│   ├── reap.sh                  # kill what a worker left running
│   ├── env-pairs.sh             # validate provisioned NAME=VALUE pairs
│   ├── worker-env.sh            # sourced before a worker call: the shared package cache
│   └── common-git-dir.sh        # a worktree's canonical common git dir; --roots is the containment tripwire
├── tests/                       # one bash test per script, plus this README's
└── README.md                    # this file
```

## The one fixed path

Other plugins cannot know where infra is installed (a marketplace cache dir, a dev checkout).
`link-kit.sh` runs on every SessionStart and points `~/.claude/kit/infra` at this plugin and
`~/.claude/kit/personal-tools` at that one. Callers use those paths, never by relative path:

```bash
bash ~/.claude/kit/infra/scripts/review-counts.sh <review-file>
```

`/orchestrate` is the exception: its scripts take infra from their own install's sibling (falling
back to the link) and a run pins it in `run.env` at launch, because any session's SessionStart can
relink the shared link mid-run.

## Boxes

A box is a per-role `CLAUDE_CONFIG_DIR` at `~/.claude/kit/boxes/<role>`, built by `link-kit.sh`:
the user's credentials (symlinked), a `CLAUDE.md`, and a `settings.json` with auto-memory off,
the account's synced claude.ai plugins and skills off, and the five-minute prompt cache on —
none of the user's MCP servers, plugins, skills or memory. The implementer box also runs
personal-tools' worktree guard.

The box `CLAUDE.md` is the role's contract from `boxes/<role>/` followed by the user's global
`~/.claude/CLAUDE.md` minus its `## Worktrees` section. The planner and implementer also load the
[ponytail](https://github.com/DietrichGebert/ponytail) plugin, linked at `~/.claude/kit/ponytail`;
without it or `node` they run without it and say so in the run dir's `run.log`.

Models are fixed per tier in `run-issue.sh`; a `~/.claude/model-tiers.json` override is no longer read.

## Review

- **`review-cmd.sh issue <model> <effort> <base-sha> <issue> [--scoped <rundir>] [--context <file>] [--prompt-file <file>]`**
  prints a `claude -p` argv (NUL-delimited) that runs `my-review` in the reviewer box on
  `<base-sha>..HEAD`. `--scoped` makes a fix round re-check the last round's findings.
- **`review-cmd.sh integration <model> <effort> <base-sha> <head-sha>`** — the end-of-run
  review of the whole folded range, for serious problems inside one slice or across slices.
- **`review-counts.sh <file>`** prints `<H> high, <M> medium, <L> low`; `--findings <round>`
  prints ledger lines instead. Format drift exits 1: an unreadable review is never a clean one.

The caller runs the reviewer from a disposable clone with `TMPDIR` beside it. That bounds file
damage; it is not a sandbox.

## Worker plumbing

- **`reap.sh <runid>/<issue>`** — every worker call is tagged `ORCH_WORKER=<runid>/<issue>`;
  this TERMs then KILLs whatever still carries the tag (a backgrounded build that outlived its
  group). Linux-only; a no-op elsewhere.
- **`env-pairs.sh NAME=VALUE…`** — refuses reserved names (shell launch controls, git routing,
  infra's own variables). No error quotes a value.
- **`worker-env.sh`** — sourced before a worker call; points uv and pnpm at one shared cache.
- **`common-git-dir.sh --roots <worktree>`** — refuses anything but an honest linked worktree
  (a rewritten `commondir`, the main checkout). `run-issue.sh` calls it before trusting any
  git read from a worker's worktree: the containment tripwire.
