#!/usr/bin/env bash
#
# prd-children.sh — resolve the genuine child slices of a PRD.
#
# The single source of truth for "which issues belong to PRD #N". launch.sh uses it
# to scope the run's allowlist to the PRD being built, rather than sweeping every
# `ready-for-agent` issue in the repo (#77 defect A: the repo-wide sweep built an
# unrelated issue into a PRD's branch), and to count the PRD's open children — at zero
# the caller offers to close the PRD.
#
# Usage:
#   bash prd-children.sh <prd_number>
#
# Output (machine-readable, one line per child):
#   <number> <state> <labels-csv>        # labels-csv is "-" when unlabeled
#
# launch.sh filters from there: open + ready-for-agent + not hitl/prd.
#
# A "genuine" child carries a real `Part of #N` (or `Part of owner/repo#N`) trailer
# on its own line.  GitHub's
# --search is tokenized full-text, so it also returns prefix collisions (a slice
# of #10 when you searched #1) and bodies that merely *quote* the convention in
# prose.  Both are dropped by re-reading each candidate's body.  When the search
# comes back empty, every issue is listed with its body and filtered locally
# instead, since the search index can miss real children.
#
# Backend: GitHub Issues via `gh` only — no `gh api`, no PR operations.
# Fail open: missing dependencies, a missing argument, or gh errors exit 0
# silently.  An empty scope means "build nothing" (safe), which beats guessing.

command -v python3 >/dev/null 2>&1 || exit 0
command -v gh      >/dev/null 2>&1 || exit 0

[ $# -ge 1 ] || exit 0

PRD_NUMBER="${1//[[:space:]]/}"
[ -n "$PRD_NUMBER" ] || exit 0

case "$PRD_NUMBER" in
    *[!0-9]*) exit 0 ;;   # not a bare number — fail open rather than shell out with junk
esac

export INPUT_PRD="$PRD_NUMBER"

python3 <<"PY" || exit 0
import json, os, re, subprocess, sys

prd_number = os.environ.get("INPUT_PRD", "").strip()
if not prd_number:
    sys.exit(0)


def gh(*args):
    """Run a gh command and return its stdout, or None on error."""
    try:
        result = subprocess.run(
            ["gh"] + list(args),
            capture_output=True, text=True, timeout=30,
        )
    except Exception:
        return None
    if result.returncode != 0:
        return None
    return result.stdout.strip()


def get_body(issue_number):
    """Return an issue's body text, or None when the fetch itself failed.

    The None-vs-'' distinction matters: an empty body means "no trailer, not a
    child", while a failed fetch means "cannot tell" — and the caller keeps
    those, because silently dropping a genuine child would narrow /orchestrate's
    scope.
    """
    out = gh("issue", "view", str(issue_number), "--json", "body")
    if out is None:
        return None
    try:
        return json.loads(out).get("body") or ""
    except Exception:
        return None


# A real trailer sits on its own line.  Anchoring to the line also rules out the
# prefix collisions --search hands back (#10 / #100 when you asked for #1).
# Slices sometimes carry the repo-qualified form (`Part of owner/repo#N`), so an optional
# owner/repo is allowed before the `#`.
# ponytail: any owner/repo matches; check it against this repo if cross-repo PRDs appear.
exact_pattern = re.compile(
    r"(?m)^[Pp]art\s+of\s+(?:[\w.-]+/[\w.-]+)?#" + re.escape(prd_number) + r"\s*$"
)

out = gh(
    "issue", "list",
    "--search", "Part of #%s" % prd_number,
    "--state", "all",
    "--json", "number,state,labels",
    "--limit", "200",
)
try:
    candidates = json.loads(out) if out else []
except Exception:
    candidates = []

if not candidates:
    # The search index can miss real children (freshly renamed repo, bulk-created
    # issues), and an empty result must not read as "no children".  Enumerate the
    # repo's issues with their bodies and let the trailer regex decide.
    # ponytail: capped at 1000 issues; page through if a repo outgrows that.
    out = gh(
        "issue", "list",
        "--state", "all",
        "--json", "number,state,labels,body",
        "--limit", "1000",
    )
    try:
        candidates = json.loads(out) if out else []
    except Exception:
        sys.exit(0)

for child in candidates:
    number = child.get("number")
    if number is None:
        continue

    body = child["body"] if "body" in child else get_body(number)
    if body is not None and not exact_pattern.search(body):
        # Body fetched, no genuine trailer — a --search false positive.  Drop it.
        continue
    # body is None (unverifiable) -> keep: fail open, see get_body.

    state = (child.get("state") or "").lower() or "unknown"
    names = [
        lbl.get("name")
        for lbl in (child.get("labels") or [])
        if isinstance(lbl, dict) and lbl.get("name")
    ]
    print("%d %s %s" % (number, state, ",".join(names) if names else "-"))

sys.exit(0)
PY
