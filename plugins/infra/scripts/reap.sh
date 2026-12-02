#!/usr/bin/env bash
#
# reap.sh — kill what a worker left running.
#
# Usage:
#   bash reap.sh <runid>/<issue>    # that issue's processes (exact tag)
#   bash reap.sh <runid>/           # every worker process of the run
#   bash reap.sh --list <tag>       # print the matching pids, one per line; kill nothing
#
# spawn.sh exports ORCH_WORKER=<runid>/<issue> into the worker's environment, and children
# inherit it — through setsid, nohup and a daemonizing double fork too. A backgrounded build
# (`nix build &`) the worker never waited for outlives the worker's process group, so a group
# kill cannot find it; the tag can. Matching processes get TERM, a few seconds, then KILL.
#
# Never kills itself or an ancestor: the spawn wrapper calls this and carries the tag too.
# Reads /proc/<pid>/environ, so it is Linux-only and a silent no-op elsewhere.
#
# Output: `reaped N process(es)`. Exit 0 whether or not anything matched.

set -uo pipefail

die() { echo "error: $*" >&2; exit 1; }
USAGE="usage: reap.sh [--list] <runid>/<issue> | <runid>/"

LIST=""; [ "${1:-}" = "--list" ] && { LIST=1; shift; }
[ $# -eq 1 ] || die "$USAGE"
TAG="$1"
case "$TAG" in */*) ;; *) die "$USAGE" ;; esac
case "$TAG" in *[!A-Za-z0-9._/-]*|/*) die "tag may only contain [A-Za-z0-9._/-], got '$TAG'" ;; esac
[ -d /proc/self ] || { [ -n "$LIST" ] || echo "reaped 0 process(es) (no /proc here)"; exit 0; }

PROTECT=" $$ "
p=$$
while [ "${p:-0}" -gt 1 ]; do
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    PROTECT="$PROTECT${p:-0} "
done

# Per-user daemons a worker's command can start on first use (an ssh ControlMaster, gpg-agent
# for a signed commit, a credential helper) and that every other session on the machine then
# shares: they carry the tag but are not the worker's, so they are never killed. A daemon not
# listed here is still reaped.
shared() {
    case "$(cat "/proc/$1/comm" 2>/dev/null)" in
        ssh|ssh-agent|gpg-agent|dirmngr|scdaemon|keyboxd|git-credential*|sccache|watchman) return 0 ;;
    esac
    return 1
}

# One grep pass over every environ (-z: one NUL-separated variable per record), not a fork per
# process: escalate.sh calls --list on every check of a running worker.
matches() {
    local env pid
    if [ "${TAG%/}" != "$TAG" ]; then
        grep -lsaz -E "^ORCH_WORKER=${TAG//./\\.}" /proc/[0-9]*/environ
    else
        grep -lsazxF "ORCH_WORKER=$TAG" /proc/[0-9]*/environ
    fi | while read -r env; do
        pid="${env#/proc/}"; pid="${pid%/environ}"
        case "$PROTECT" in *" $pid "*) continue ;; esac
        shared "$pid" && continue
        echo "$pid"
    done
}

PIDS="$(matches)"
[ -z "$LIST" ] || { [ -z "$PIDS" ] || echo "$PIDS"; exit 0; }
N=0
for pid in $PIDS; do kill -TERM "$pid" 2>/dev/null && N=$((N + 1)); done
if [ "$N" -gt 0 ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 0.5
        LEFT=""
        for pid in $PIDS; do kill -0 "$pid" 2>/dev/null && LEFT="$LEFT $pid"; done
        [ -n "$LEFT" ] || break
    done
    for pid in ${LEFT:-}; do kill -KILL "$pid" 2>/dev/null; done
fi
echo "reaped $N process(es)"
