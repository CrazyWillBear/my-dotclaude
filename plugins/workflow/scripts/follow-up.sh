#!/usr/bin/env bash
#
# follow-up.sh — the end-of-run integration review: review the folded SHA range, and file its
# high/medium findings as ONE `ready-for-agent` follow-up issue on the highest graph
# tier. The graph is left alone. The raw review is kept at <runroot>/<runid>/integration-review.txt.
#
# Usage: bash follow-up.sh --integration <runid> <base-sha> <head-sha> <graph.json>
#
# Output: `integration-review: H high, M medium, L low → #<child> | nothing filed` on stdout.
#
# The reviewer is told to wrap up after 8 minutes (wrap-up.sh) and stopped after 14.
#
# Seams (env): INTEGRATION_WRAPUP and INTEGRATION_TIMEOUT (those limits, in seconds), as run-env.sh
# (ORCH_INFRA, ORCH_RUN_ROOT), HOME / CLAUDE_PROJECT_DIR (run-log
# keying). `gh` resolves the repo from cwd, like run-log.sh.

set -uo pipefail
# shellcheck source=run-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-env.sh"

[ "$#" -eq 5 ] && [ "$1" = --integration ] \
    || die "usage: follow-up.sh --integration <runid> <base-sha> <head-sha> <graph.json>"
RUNID="$2"; BASE="$3"; HEAD="$4"; GRAPH="$5"
check_runid "$RUNID"
need_sha() {
    local label="$1" value="$2"
    case "$value" in *[!0-9a-f]*|"") die "$label must be a resolved SHA, not a ref: '$value'" ;; esac
    [ "${#value}" -ge 7 ] || die "$label sha is too short to be unambiguous: '$value'"
}
need_sha base "$BASE"
need_sha head "$HEAD"
[ -f "$GRAPH" ] || die "no such graph file: $GRAPH"
command -v python3 >/dev/null 2>&1 || die "python3 not found"

RUN_DIR="$RUNROOT/$RUNID"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

keep_open() { awk -F'\t' -v r="$1" '$1=="finding" && $2==r && ($3=="high"||$3=="medium")'; }

file_issue() {
    local title="$1" intro="$2" tier="$3"
    {
        echo "## What to build"
        echo "$intro"
        echo
        cat "$TMP/body-findings"
        echo
        echo "End-of-run integration review (no dependents)."
        echo
        echo "## Blocked by"
        echo "None"
    } >"$TMP/body.md"

    URL="$(gh issue create --title "$title" --body-file "$TMP/body.md" \
        --label "tier:$tier" --label ready-for-agent | tail -1)" \
        || die "gh issue create failed"
    CHILD="${URL##*/}"
    case "$CHILD" in ''|*[!0-9]*) die "gh issue create returned no issue number (got '$URL')" ;; esac
}

# review_context — what the run was asked for: each merged issue, after the PRD(s) they are part of.
# From the launch graph. An issue that never merged is left out, or its work would read as missing.
review_context() {
    local merged prd
    merged="$(bash "$WF/run-log.sh" state "$RUNID" | sed -n 's/^merged=//p')" && [ -n "$merged" ] || return 1
    jq -r --arg m "$merged" '($m | split(",")) as $ms | .issues[] | select((.n | tostring) as $n | any($ms[]; . == $n))
        | "### Issue #\(.n): \(.title // "")\n\n\(.body // "")\n"' "$GRAPH" >"$TMP/issues.md" && [ -s "$TMP/issues.md" ] || return 1
    for prd in $(sed -n 's/^Part of #\([0-9][0-9]*\).*/\1/p' "$TMP/issues.md" | sort -un); do
        gh issue view "$prd" --json title,body >"$TMP/prd.json" || return 1
        jq -r --arg n "$prd" '"### PRD #\($n): \(.title)\n\n\(.body)\n"' "$TMP/prd.json" || return 1
    done
    cat "$TMP/issues.md"
}

integration_review() {
    local a counts h m l payload
    # kept in the run dir, not $TMP: a failed whole-run review must stay diagnosable
    local review="$RUN_DIR/integration-review.txt"
    local -a argv=()

    export FOLLOWUP_GRAPH="$GRAPH"
    TIER="$(FOLLOWUP_GRAPH="$GRAPH" python3 <<'PY'
import json, os, sys

rank = {"trivial": 1, "standard": 2, "complex": 3}
try:
    graph = json.load(open(os.environ["FOLLOWUP_GRAPH"]))
except Exception as exc:
    print("error: cannot read graph JSON: %s" % exc, file=sys.stderr)
    sys.exit(1)
tiers = []
for issue in graph.get("issues") or []:
    tier = issue.get("tier")
    if tier is not None:
        if tier not in rank:
            print("error: unknown issue tier %r" % tier, file=sys.stderr)
            sys.exit(1)
        tiers.append(tier)
if not tiers:
    print("error: graph has no tiered issues", file=sys.stderr)
    sys.exit(1)
print(max(tiers, key=rank.get))
PY
)" || die "cannot choose a reviewer tier from $GRAPH"

    # Highest tier complex → opus high; else sonnet xhigh, a step above its per-issue reviews.
    local model=sonnet effort=xhigh
    [ "$TIER" != complex ] || { model=opus; effort=high; }
    local -a context=(--context "$TMP/context.md")
    review_context >"$TMP/context.md" || {
        context=()
        echo "WARN: could not read the PRD and issues, so the review checked the code without them" >&2
    }
    while IFS= read -r -d '' a; do argv+=("$a"); done \
        < <(bash "$INFRA/review-cmd.sh" integration "$model" "$effort" "$BASE" "$HEAD" \
            ${context[@]+"${context[@]}"} --prompt-file "$TMP/prompt.md" \
            2>"$TMP/review-cmd-stderr")
    [ "${#argv[@]}" -gt 0 ] || die "could not build integration review command: $(cat "$TMP/review-cmd-stderr")"

    mkdir -p "$TMP/scratch" "$RUN_DIR" \
        || die "could not create an integration review scratch directory"
    git clone --quiet --shared -- "$PWD" "$TMP/checkout" \
        || die "could not clone the run branch for integration review"
    git -C "$TMP/checkout" checkout --quiet --detach "$HEAD" \
        || die "could not detach the integration review checkout at $HEAD"

    local soft="${INTEGRATION_WRAPUP:-480}" limit="${INTEGRATION_TIMEOUT:-840}" hook settings rc
    printf -v hook 'bash %q %q %q %q' "$WF/wrap-up.sh" "$(($(date +%s) + soft))" "$TMP/told" "$(((limit - soft) / 60))"
    settings="$(jq -nc --arg c "$hook" '{hooks: {PostToolUse: [{hooks: [{type: "command", command: $c}]}]}}')" \
        || die "could not build the integration reviewer's settings"
    # After `env CLAUDE_CONFIG_DIR=… claude -p`: --disallowedTools ends the argv and would eat it.
    argv=("${argv[@]:0:4}" --settings "$settings" "${argv[@]:4}")
    (cd "$TMP/checkout" && TMPDIR="$TMP/scratch" timeout -k 30 "$limit" "${argv[@]}") >"$review" <"$TMP/prompt.md"
    rc=$?
    [ "$rc" != 124 ] && [ "$rc" != 137 ] || die "integration reviewer stopped after $limit s without a verdict — review the PR by hand"
    [ "$rc" = 0 ] || die "integration reviewer failed (output kept in $review)"

    counts="$(bash "$INFRA/review-counts.sh" "$review")" \
        || die "integration review verdict could not be parsed (review kept in $review)"
    read -r h _ m _ l _ <<<"$counts"
    bash "$INFRA/review-counts.sh" "$review" --findings 1 \
        | keep_open 1 >"$TMP/findings" \
        || die "integration review findings could not be parsed"

    # A bare "No findings." on a big range is no evidence the reviewer read it (a 13-byte verdict
    # on ~90 files shipped as an all-clear). Not a failure — the format allows it — but it must not
    # read as clean: the line says so, and the PR carries it.
    UNVERIFIED=""
    if [ "$h$m$l" = 000 ]; then
        # A diff that fails is unverified too: fail closed, never read as an empty range.
        if names="$(git -C "$TMP/checkout" diff --name-only "$BASE" "$HEAD")"; then
            files="$(printf '%s\n' "$names" | grep -c .)"
        else
            files=unknown
        fi
        if { [ "$files" = unknown ] || [ "$files" -ge "${INTEGRATION_MIN_FILES:-10}" ]; } \
            && [ "$(wc -c <"$review")" -lt 100 ]; then
            UNVERIFIED=" — UNVERIFIED: the reviewer returned only a bare verdict for $files files; re-run it or review the PR by hand"
        fi
    fi
    [ ! -d "$TMP/told" ] || UNVERIFIED+=" — CUT SHORT: the reviewer ran low on time, so it may not have read everything; review the PR by hand"

    CHILD=""
    if [ -s "$TMP/findings" ]; then
        # review-counts.sh has validated and classified the review; retain its original
        # P0/P1/P2 lines in the issue body while excluding low-severity findings.
        awk '/^[ \t]*[-*][ \t]*\[P[012]\][ \t]*/ { print }' "$review" >"$TMP/body-findings"
        file_issue "Follow-up: run $RUNID — integration review findings" \
            "Findings from the end-of-run integration review of $BASE..$HEAD. Fix exactly these, nothing else:" \
            "$TIER"
    fi

    payload="$(FOLLOWUP_BASE="$BASE" FOLLOWUP_HEAD="$HEAD" FOLLOWUP_TIER="$TIER" \
        FOLLOWUP_HIGH="$h" FOLLOWUP_MEDIUM="$m" FOLLOWUP_LOW="$l" \
        FOLLOWUP_CHILD="$CHILD" python3 <<'PY'
import json, os

child = os.environ["FOLLOWUP_CHILD"]
print(json.dumps({"base": os.environ["FOLLOWUP_BASE"],
                  "head": os.environ["FOLLOWUP_HEAD"],
                  "tier": os.environ["FOLLOWUP_TIER"],
                  "high": int(os.environ["FOLLOWUP_HIGH"]),
                  "medium": int(os.environ["FOLLOWUP_MEDIUM"]),
                  "low": int(os.environ["FOLLOWUP_LOW"]),
                  "child": int(child) if child else None}))
PY
    )" || die "could not build integration-review log payload"
    bash "$WF/run-log.sh" append "$RUNID" integration-review "$payload" \
        || die "integration review finished, but the run-log append failed"

    if [ -n "$CHILD" ]; then
        echo "integration-review: $h high, $m medium, $l low → #$CHILD$UNVERIFIED"
    else
        echo "integration-review: $h high, $m medium, $l low → nothing filed$UNVERIFIED"
    fi
}

integration_review
