---
name: adhoc
description: Build one explicit unit of work as a one-issue /orchestrate run in the background — writes or reuses a GitHub issue, plans, builds and reviews it with boxed workers at its tier, and ends in one PR. Several can run at once. Use for "/adhoc", or when /orchestrate routes a single explicit task here.
argument-hint: "<what to build, where, and how you'd know it's done> | #<issue>"
allowed-tools: Read, Grep, Bash, Agent, Skill, AskUserQuestion
---

One unit of work, built by `/orchestrate`'s workers while the session stays free. **What**,
**Where** and **Done** are all in the message or in the issue it names (if one is missing, discuss
— build nothing). Scripts run it; you file the issue, launch, and act when the driver exits.
`$S` below is `${CLAUDE_PLUGIN_ROOT}/scripts`. Call `handle-report.sh` with a 10-minute Bash timeout
(`timeout: 600000`), and run `end-run.sh` with `run_in_background: true`: both can outlast the default.

# Start

1. **Base** — the run builds on the current branch and its PR goes back into it.
   `git ls-remote --exit-code --heads origin <branch>` must find it; if not, stop and say so.
   Uncommitted changes are not in the run: say so if the tree is dirty. Unpushed commits are, and
   the PR publishes them: if `git log --oneline origin/<branch>..HEAD` lists any, show them and ask.
2. **Tier** — the issue's `tier:*` label if it has one. Else classify by the `/classify-task`
   rubric, with no Explore fan-out. Never prompt to confirm it; say what you picked. A
   `not routable:` rationale stops here.
3. **Issue** — the workers read only the issue, its maintainers' comments and its PRD, never this
   conversation.
   - **One was named:** `gh issue view <N> --json title,body,labels,state`. A closed one, or one
     labelled `hitl` or `prd`, or one with an open `## Blocked by` issue, is not built. Add anything decided here that it does not say with
     `gh issue comment`, and the tier label if missing.
   - **Else file one**, with every decision made here:
     `gh issue create --title "<title>" --label tier:<t> --body-file <tmp>`, the body being
     `## What to build`, `## Acceptance criteria` and `## Blocked by` (`None - can start immediately`).

   `gh label create tier:<t>` first if the repo lacks it.
4. **Launch** — `bash "$S/launch.sh" <runid> --issues <N>`, with runid
   `$(date +%Y%m%d-%H%M%S)-<repo dir name>-<N>`. `error: …` or exit 2 (base behind upstream:
   pull, or rerun with `--allow-behind`) → report it verbatim and stop.
   Do not `EnterWorktree`: the session stays where it is.
5. **Drive** — `bash "$S/drive.sh" <runid>` with `run_in_background: true`. Say the issue, tier and
   run id, then carry on or end your turn: never wait or poll. Its exit wakes you.

Several can run at once, each its own run: name the issue in everything you relay.

# When the driver exits

| its output has | you do |
|---|---|
| `pr: <url>` | the run is over: paste its table and `pr:` line, any `NOTE:` line, and any cleanup it says FAILED |
| `pr: none — … failed` | the work is merged but no PR is up: relay why; once fixed, `bash "$S/end-run.sh" <runid> --adhoc` |
| `needs-human`, `conflict`, `unchecked` or `merging` | follow that line's row in the loop table of `${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/SKILL.md`; after its `handle-report.sh` command, start `drive.sh` again instead of looping (never run `--wait` yourself). A question about moving to the complex tier goes to the owner: never answer it yourself |
| `drive: #N is held` | relay why, and any `work kept on` branch; ask: retry (`--retry`, then start `drive.sh` again; after a review that never ran, e.g. an expired sign-in, it starts at the review) or give up (`bash "$S/end-run.sh" <runid> --adhoc`) |
| `paused: #N` with no line above | its stored question is unreadable: `handle-report.sh <runid> --hold <N>`, then start `drive.sh` again |
| `nothing-to-do:`, or an `error:` with nothing admitted | relay it, then clean up: `bash "$S/end-run.sh" <runid> --adhoc` |
| any other `error: …`, or it was killed | relay it verbatim and start `drive.sh` again (a killed driver loses nothing). The same error twice: `handle-report.sh <runid> --detach`, then stop |

To cancel or redirect a run whose driver is running, stop that background task first, then
`handle-report.sh <runid> --hold <N>`; give up as above.

Asked how one is going, spawn a haiku agent to read the issue's comments and answer.
