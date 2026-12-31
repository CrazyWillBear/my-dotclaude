#!/usr/bin/env bash
#
# link-kit.sh — SessionStart hook: point ~/.claude/kit/infra at this plugin's root, link
# ~/.claude/kit/personal-tools, and build the worker boxes under ~/.claude/kit/boxes/.
#
# Other plugins cannot know where infra is installed (a marketplace cache path, a
# dev checkout), so they call its scripts through this one fixed address instead:
#   bash ~/.claude/kit/infra/scripts/review-counts.sh <review-file>
# Nothing calls across plugins except into infra, and only through this link — except
# /orchestrate's run-env.sh, which prefers its own sibling infra install and pins it per run,
# because this hook relinks the shared link on every SessionStart.
#
# personal-tools is linked too: the reviewer box needs `--plugin-dir` for my-review and the
# implementer box's settings run worktree-guard.sh, and a marketplace install has no stable
# sibling path (versioned cache dirs), so it is found as a checkout sibling or through
# installed_plugins.json.
#
# A BOX is a per-role CLAUDE_CONFIG_DIR for /orchestrate's one-shot `claude -p` workers: the
# user's credentials (symlinked), the role's CLAUDE.md followed by the user's global CLAUDE.md
# (minus `## Worktrees`: a worker is handed its worktree), and a settings.json with auto-memory
# off and only the hooks the role needs — none of the user's MCP servers, plugins, skills or
# memory, which cost every launch ~16k tokens before it read a word of its task. Ponytail is
# linked at ~/.claude/kit/ponytail for run-issue.sh to load with `--plugin-dir`.
#
# Idempotent; repoints a stale or dangling link. Refuses (exit 1) if a real file or
# directory sits at the infra path — a hook never deletes user files. Silent on success:
# SessionStart stdout lands in the session's context.

set -uo pipefail

# pwd -P: run through the link itself, a logical path would point the link at itself.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
# $HOME is not guaranteed: systemd units, `env -i` and some hook harnesses run without it,
# and under `set -u` a bare expansion aborts this hook before it can report anything. Named
# once because it is used twice.
HOME_DIR="${HOME:-/nonexistent}"
LINK="$HOME_DIR/.claude/kit/infra"

if [ -e "$LINK" ] && [ ! -L "$LINK" ]; then
    echo "infra: $LINK exists and is not a symlink — remove it so other plugins can reach infra's scripts" >&2
    exit 1
fi
mkdir -p "$HOME_DIR/.claude/kit" || exit 1
# ponytail: concurrent SessionStarts race the unlink/create; the winner's link is equally valid
ln -sfn "$ROOT" "$LINK" 2>/dev/null || [ -L "$LINK" ]

# --- personal-tools and ponytail ----------------------------------------------------
CFG="${CLAUDE_CONFIG_DIR:-$HOME_DIR/.claude}"
PT_LINK="$HOME_DIR/.claude/kit/personal-tools"
PONY_LINK="$HOME_DIR/.claude/kit/ponytail"

# installed_plugin <name> — its install path from installed_plugins.json, nothing if unknown
installed_plugin() {
    [ -f "$CFG/plugins/installed_plugins.json" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -r --arg p "$1@" 'first(.plugins | to_entries[] | select(.key | startswith($p))
        | .value[0].installPath) // empty' "$CFG/plugins/installed_plugins.json" 2>/dev/null
}
# kit_link <link> <dir> — point link at dir, if there is one; a real file at link is never replaced
kit_link() {
    [ -n "$2" ] && [ -d "$2" ] || return 0
    if [ -e "$1" ] && [ ! -L "$1" ]; then
        echo "infra: $1 exists and is not a symlink — remove it so the worker boxes can reach the plugin" >&2
    else
        ln -sfn "$2" "$1" 2>/dev/null || [ -L "$1" ]
    fi
}

if [ -d "$ROOT/../personal-tools/scripts" ]; then
    PT="$(cd "$ROOT/../personal-tools" && pwd -P)"
else
    PT="$(installed_plugin personal-tools)"
fi
kit_link "$PT_LINK" "$PT"

PONY="$(installed_plugin ponytail)"
if [ ! -d "$PONY" ] && [ -L "$PONY_LINK" ]; then rm -f "$PONY_LINK"; fi   # uninstalled
kit_link "$PONY_LINK" "$PONY"

# --- worker boxes -------------------------------------------------------------------
# box_rules <role> — the role's contract, then the user's global rules
box_rules() {
    cat "$ROOT/boxes/$1/CLAUDE.md"
    [ -f "$CFG/CLAUDE.md" ] || return 0
    printf '\n---\n\nThe rest is the global CLAUDE.md of the user you work for. Where it conflicts with the\ncontract above, the contract wins.\n\n'
    # a "# comment" inside a fenced block is not a heading
    awk '/^[[:space:]]*(```|~~~)/{ fence = !fence } !fence && /^##? /{ skip = ($0 == "## Worktrees") } !skip' "$CFG/CLAUDE.md"
}
BOX_ROOT="${CLAUDE_BOX_ROOT:-$HOME_DIR/.claude/kit/boxes}"

# A token refresh inside a box replaces its credentials symlink with a regular file (the CLI
# writes by rename), and from then on that file holds the live tokens. Before re-linking,
# the box file with the LATEST `claudeAiOauth.expiresAt` across all boxes is copied back to
# the user's (atomically, private) if it beats theirs — so a refresh is never lost and a
# re-link never clobbers newer tokens. A file with no refresh token (a box that cleared its
# credentials after a rejected refresh) is never copied. Residual risk, not covered: a
# refresh that ROTATES the refresh token mid-run leaves the other side stale until the next
# SessionStart (README § The stable address).
expires() { jq -r 'if (.claudeAiOauth.refreshToken // "") == "" then -1 else (.claudeAiOauth.expiresAt // 0) end' "$1" 2>/dev/null || echo -1; }
if command -v jq >/dev/null 2>&1; then
    best=""; best_exp="$( [ -f "$CFG/.credentials.json" ] && expires "$CFG/.credentials.json" || echo -1)"
    for role in implementer planner reviewer; do
        f="$BOX_ROOT/$role/.credentials.json"
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        e="$(expires "$f")"
        case "$e" in ''|*[!0-9-]*) continue ;; esac
        [ "$e" -gt "${best_exp:--1}" ] 2>/dev/null && { best="$f"; best_exp="$e"; }
    done
    # Only `claudeAiOauth` is taken from the box: the rest of the user's file (MCP server
    # OAuth tokens, which rotate too) is theirs and newer than any box snapshot.
    if [ -n "$best" ]; then
        ( umask 077
          if [ -f "$CFG/.credentials.json" ]; then
              jq -c --slurpfile b "$best" '.claudeAiOauth = $b[0].claudeAiOauth' "$CFG/.credentials.json"
          else
              jq -c '{claudeAiOauth}' "$best"
          fi >"$CFG/.credentials.json.box-sync.$$" \
            && mv -f "$CFG/.credentials.json.box-sync.$$" "$CFG/.credentials.json" ) 2>/dev/null
        rm -f "$CFG/.credentials.json.box-sync.$$"
    fi
fi
# What every box's settings.json holds. The account's claude.ai plugins and skills sync into any config dir
# unless told not to, and the bundled skills load too: thousands of tokens on every call that no worker uses. A worker is one run of
# calls minutes apart, so it takes the five-minute cache (1.25x to write) over a subscription's one-hour one (2x).
BOX_SETTINGS='"autoMemoryEnabled":false,"syncClaudeAiPlugins":false,"syncClaudeAiSkills":false,"env":{"FORCE_PROMPT_CACHING_5M":"1","CLAUDE_CODE_DISABLE_BUNDLED_SKILLS":"1"}'
for role in implementer planner reviewer; do
    box="$BOX_ROOT/$role"
    mkdir -p "$box" || continue
    creds="$box/.credentials.json"
    ln -sfn "$CFG/.credentials.json" "$creds" 2>/dev/null
    # temp + rename: another session's SessionStart must never show a worker a half-written file
    box_rules "$role" >"$box/CLAUDE.md.$$" 2>/dev/null && mv -f "$box/CLAUDE.md.$$" "$box/CLAUDE.md"
    rm -f "$box/CLAUDE.md.$$"
    # else ponytail's SessionStart hook tells the worker to offer the user a status line
    [ "$role" = reviewer ] || touch "$box/.ponytail-statusline-nudged" 2>/dev/null
    if [ "$role" = implementer ]; then
        # The primary-checkout guard every interactive session has, so a boxed worker that
        # wanders out of its worktree is stopped the same way.
        printf '{%s,"hooks":{"PreToolUse":[{"matcher":"Edit|Write|NotebookEdit","hooks":[{"type":"command","command":"bash \\"%s\\""}]}]}}\n' \
            "$BOX_SETTINGS" "$PT_LINK/scripts/worktree-guard.sh" >"$box/settings.json"
    else
        printf '{%s}\n' "$BOX_SETTINGS" >"$box/settings.json"
    fi
    # Box transcripts are scratch: a run deletes its own at the end; this catches the rest.
    [ -d "$box/projects" ] && find "$box/projects" -type f -mtime +7 -delete 2>/dev/null
done
exit 0
