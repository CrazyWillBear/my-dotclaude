---
name: verify-plan
description: Check whether the plan(s)/PRD(s)/issue-slice(s) under discussion still match the decisions made in this session — a sonnet subagent reads the current session log, later decisions win, and reports drift read-only. Use for "/verify-plan", "does my plan still match what we decided?".
argument-hint: "[optional: which plan/PRD/issue to check; empty = infer from the conversation]"
model: inherit
allowed-tools: Read, Grep, Glob, Bash, Agent
---

Check whether the written artifacts under discussion still match the decisions made in this
session. A fresh sonnet subagent reads the session transcript and each target, then reports
contradictions and omissions. Read-only — nothing is edited.

## Step 1 — Resolve the session log path

Run this in a Bash block. The key is sha1 of the canonical `--git-common-dir` — identical
from the primary checkout and every linked worktree, so the stash survives EnterWorktree
(the hook keys the same way, via python hashlib — not `sha1sum`, which isn't on macOS by
default):

```bash
gcd="$(git rev-parse --git-common-dir 2>/dev/null)"
if [ -n "$gcd" ]; then root="$(cd "$gcd" && pwd -P)"; else root="$(pwd)"; fi
key="$(python3 -c 'import hashlib,sys; print(hashlib.sha1(sys.argv[1].encode()).hexdigest()[:16])' "$root")"
stash="${TMPDIR:-/tmp}/verify-plan-session-$key.path"
log="$([ -s "$stash" ] && cat "$stash" | tr -d '\n')"
# Stale-path fallback: entering a worktree moves the transcript to another
# ~/.claude/projects/<slug>/ dir — relocate it by session id (the filename).
if [ -n "$log" ] && [ ! -s "$log" ]; then
  log="$(ls -t "$HOME"/.claude/projects/*/"$(basename "$log")" 2>/dev/null | head -1)"
fi
printf '%s\n' "$log"
```

If `$stash` is **missing or empty**, or `$log` resolves to no readable file: hard error,
stop. Tell the user:

> The session pointer isn't set yet — this usually means the hook hasn't fired yet.
> Run `/reload-plugins`, submit one prompt (anything), then re-run `/verify-plan`.

Do nothing else until the user addresses this.

## Step 2 — Distil, then measure the distilled file

**Never measure the raw transcript.** It is mostly not conversation: on a real design
session, 1.71 MB of JSONL held ~336 KB of thinking, ~265 KB of tool results, ~137 KB of
tool-call parameters and ~190 KB of harness bookkeeping around just ~138 KB of dialogue.
Guarding on the raw size trips the cap on exactly the long, reversal-heavy sessions where
this check is most worth running — and it makes the subagent read 12x the tokens it needs.

So distil first, and use the distilled file everywhere below (including as the log path
handed to the subagent in Step 4):

```bash
out="$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/distill-transcript.sh" "$log" \
        | sed -n 's/.* out=//p')"
[ -s "$out" ] || { echo "distil failed"; exit 1; }
log="$out"
bytes="$(wc -c < "$log")"
marker="${TMPDIR:-/tmp}/verify-plan-oversize-$key"
```

The distiller keeps **every** non-blank user/assistant text block, in order, labelled by
role, plus AskUserQuestion's questions and answers (`USER DECISION`) and messages typed
mid-turn, and drops everything else. `thinking` is dropped deliberately even though it is the
largest single category — it is reasoning the user never saw, containing positions worked
through and discarded before speaking, so feeding it to a decisions-verifier invites
mismatches against things that were never decided.

The size guard still applies, on the distilled size:

- `bytes` ≤ **600000** (≈ 150k tokens): remove any stale marker (`rm -f "$marker"`),
  proceed to Step 3.
- `bytes` > 600000 and `$marker` **absent**: write the marker (`touch "$marker"`),
  then hard-stop. Report the measured size (e.g. "session log is ~410k bytes, over the
  ~150k-token cap") and tell the user that re-running `/verify-plan` once more will
  override the guard and proceed.
- `bytes` > 600000 and `$marker` **present**: remove the marker (`rm -f "$marker"`),
  then proceed to Step 3 — this is the override run.

## Step 3 — Assemble target refs

From the conversation, gather the concrete refs of the plan/PRD/issue-slices in play:
- **File paths** (e.g. `PLAN.md`, a plan file under `~/.claude/plans/`, a PRD
  markdown file in the repo)
- **GitHub issue numbers** (the `prd`-labeled tracking issue and/or its slices, read
  live with `gh issue view <n>`)

`$ARGUMENTS`, if provided, narrows or overrides what to check. Pass **refs, not pasted
content** — the subagent reads each source live so the review is never against a stale
paraphrase. If you can't identify any target from the conversation and no `$ARGUMENTS`
were given, ask the user which artifact to check rather than guess.

## Step 4 — Spawn the subagent

Call the `Agent` tool with `subagent_type: "general-purpose"` and `model: "sonnet"`.
(There is no `effort` parameter on `Agent` — don't try to pass one.)

**Keep the prompt short.** A terse prompt is both far faster (a verbose, heavily
structured prompt makes the subagent read the log in tiny chunks and crawl — ~10× slower)
*and* sharper. Use roughly this, filling in the refs from Step 3 and the path from Step 1:

> Read the target(s) `<refs assembled in Step 3 — file paths; `gh issue view <n>` for
> GitHub issues>` and the session log `<resolved transcript path>` (JSONL of the
> conversation that produced them).
>
> Does each target match the decisions made in the session? Later decisions override
> earlier ones. Report any contradictions or omissions, read-only. Lead with
> `VERDICT: ALIGNED` or `VERDICT: MISMATCHES (n)`.

## Step 5 — Report the verdict

Lead with the subagent's verdict line. Then give the mismatches, if any, one bullet each
(what the target says, what the session decided). Drop the confirmations of what matched
unless the user asks. Do not soften or reinterpret a mismatch.
