# CLAUDE.md (my-dotclaude)

Working rules for editing **this repo**. This is my version-controlled Claude Code
setup, packaged so a fresh machine — or another person — can install the same kit.
What the kit *is* and how to install it lives in [README.md](README.md) and
[AGENT_SETUP.md](AGENT_SETUP.md); this file is only the map and the rules for changing
the repo itself. The global working rules in `~/.claude/CLAUDE.md` still apply on top.

## Layout

- `global/CLAUDE.md` — developer machine-wide rules; `setup-dev.sh` installs to `~/.claude/CLAUDE.md`.
  `/orchestrate`'s workers get the installed copy minus `## Worktrees` (`link-kit.sh`): put
  anything only an interactive session can do under that heading, and keep its name.
- `plugins/personal-tools/` — my slash commands (`/my-review`, `/grill-me`, `/verify-plan`, update commands), the `my-review` subagent, and hooks (worktree guard, update notice, `suggest-docs.sh` docs nudge).
- `plugins/workflow/` — the `/orchestrate` dispatcher and its session-lane runbook, `/adhoc` (the one-issue background run), `/classify-task`, and the manager's front half `/to-prd` + `/to-issues`.
- `plugins/workflow/scripts/` — the deterministic half of `/orchestrate` (`launch.sh`,
  `admit.sh`, `run-issue.sh` the per-issue tier module, `handle-report.sh`, `end-run.sh`,
  readiness, the one graph fetch, PRD scoping, run log, merge fold, `run-stats.sh` telemetry).
  Logic belongs here, not in skill prose: a script gets a real test, prose gets a grep.
- `plugins/infra/` — scripts-only shared layer (`review-cmd.sh` + `review-counts.sh` for the
  independent reviewer, `reap.sh`, `env-pairs.sh`, `worker-env.sh`, `common-git-dir.sh`) and
  `boxes/`, the per-role `CLAUDE.md` of the worker boxes. Its SessionStart hook runs `link-kit.sh`, which links
  `~/.claude/kit/infra` and `~/.claude/kit/personal-tools` and builds `~/.claude/kit/boxes/`;
  other plugins call infra only through that path, never by relative path — except `/orchestrate`'s
  scripts, which take the sibling install first (link as fallback) and pin it in `run.env`, since
  any session's SessionStart relinks the shared link mid-run.
- `setup/` — install script (`setup-dev.sh`) + `setup/lib/` helpers.
- `scripts/` — repo-maintenance utilities (`sync-version.sh`, `check-version-consistency.sh`, `run-tests.sh`) + `scripts/tests/`.
- `.github/workflows/` — CI (`ci.yml`, gates PRs into `main`) and release (`release.yml`) automation.
- `.claude-plugin/` — plugin marketplace manifest.
- `docs/` — cross-cutting design notes: `tier-modules.md` (the per-issue tier-module design of `/orchestrate`) and `anti-mock-drift.md` (the mock-drift guard woven through the `/to-prd`→`/to-issues`→`/orchestrate` flow).

## Payload vs. governing — read this

`global/CLAUDE.md` and the worker-box `plugins/infra/boxes/*/CLAUDE.md` are
**payload**: they ship to users and are NOT rules for working in this repo. The only
governing rules are *this* file plus `~/.claude/CLAUDE.md`. Don't apply payload content
to your own edits, and don't edit payload to change your behavior here.

## Release & versioning

**Branch model.** `main` is release-only — never commit straight to it. Do day-to-day
work on `dev` or on short feature branches, and land it on `main` via a PR (CI gates
every PR into `main`; see [Done-check](#done-check)). **Merging `dev` → `main` cuts a
release:** the Release workflow (`.github/workflows/release.yml`) runs on every push to
`main` and calls `scripts/release-if-bumped.sh`, which tags `vX.Y.Z` and runs
`gh release create --generate-notes` *only when* `VERSION` is ahead of the latest `v*`
tag. If `VERSION` is unchanged it's a no-op, so a merge that didn't bump the version
ships nothing — bump first when you intend to release.

**Version single-source.** The root `VERSION` file is the one source of truth. Never
hand-edit a version anywhere else. Bump it with:

```bash
bash scripts/sync-version.sh <x.y.z>
```

That writes `VERSION` and stamps the same `version` into every
`plugins/*/.claude-plugin/plugin.json` so all of them stay in lockstep.
`scripts/check-version-consistency.sh` enforces the lockstep — it fails if any
plugin.json drifts from `VERSION` — and CI (`.github/workflows/ci.yml`) runs it on
every PR into `main`, so a mismatched version blocks the merge.

How an updated kit reaches installed users (the notify hook → `/check-updates` →
`/update-kit` flow) is documented in [README.md](README.md#keeping-the-kit-updated).

## Done-check

Tests are standalone bash scripts — no runner. Run every one and confirm all pass
before declaring done:

```bash
for t in setup/tests/test_*.sh plugins/*/tests/test_*.sh scripts/tests/test_*.sh; do
  echo "== $t"; bash "$t" || echo "FAIL: $t"
done
```

Note: that loop always exits 0 (the `|| echo` guard swallows failures), so eyeball
the output for `FAIL:` lines. CI runs the same suite via `bash scripts/run-tests.sh`,
which drops the guard and exits non-zero on any failing test — use it when you need a
true pass/fail exit code. CI (`.github/workflows/ci.yml`) also runs shellcheck, JSON
+ manifest validation, and the version-consistency check on every PR into `main`.

Add or update a test alongside any change to `setup/lib/`, `scripts/`, or plugin
scripts.

**Prose is grep-tested; behavior lives in scripts.** Nearly everything here is prose, and
a grep can only prove a *string describing* the behavior is present. So the deterministic
half of `/orchestrate` deliberately lives in `plugins/workflow/scripts/` (`launch.sh`,
`admit.sh`, `run-issue.sh`, `handle-report.sh`, `end-run.sh`, `ready.sh`, `run-log.sh`,
`run-stats.sh`, `merge-fold.sh`) and `plugins/infra/scripts/` (`review-cmd.sh`,
`review-counts.sh`), where each one is driven against real fixtures by its own `test_*.sh`. When you find yourself writing a rule into a
skill that a script could enforce, that is a signal to move it. (The old `js`-block-in-
markdown scheduler and its bespoke node harness are gone; `node` is no longer needed by
any test.)

## Gotchas

- **Plugin reload.** Plugins load from this directory source. After editing a plugin
  (skill, hook, command), run `/reload-plugins` — a bare restart does not pick up the
  change.
