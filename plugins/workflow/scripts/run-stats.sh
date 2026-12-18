#!/usr/bin/env bash
#
# run-stats.sh — read-only per-tier summary of run-issue.sh's telemetry (docs/tier-modules.md
# § Telemetry): issues, escalation rate, mean review rounds, $ per issue and p90 implementer
# peak context, per first tier (tier_label). Never written to; end-run.sh does not call it.
#
# Usage: run-stats.sh [--repo owner/repo] [--since YYYY-MM-DD] [--prd N]
# Reads ${ORCH_STATS_FILE:-~/.claude/orchestrate-stats.jsonl}.

set -uo pipefail

exec python3 - "${ORCH_STATS_FILE:-${HOME:-/nonexistent}/.claude/orchestrate-stats.jsonl}" "$@" <<"PY"
import argparse, json, math, sys
ap = argparse.ArgumentParser(prog="run-stats.sh")
ap.add_argument("--repo"); ap.add_argument("--since"); ap.add_argument("--prd", type=int)
a = ap.parse_args(sys.argv[2:])
recs = []
try:
    with open(sys.argv[1]) as f:
        for line in f:
            try: r = json.loads(line)
            except ValueError: continue
            if (isinstance(r, dict) and (a.repo is None or r.get("repo") == a.repo)
                    and (a.since is None or str(r.get("ts", "")) >= a.since)
                    and (a.prd is None or r.get("prd") == a.prd)):
                recs.append(r)
except OSError:
    pass
if not recs:
    print("no telemetry matches"); sys.exit(0)
order = ["trivial", "standard", "complex"]
tiers = sorted({str(r.get("tier_label")) for r in recs}, key=lambda t: (order.index(t) if t in order else 9, t))
print("%-9s %6s %9s %7s %10s %10s" % ("tier", "issues", "escalated", "rounds", "usd/issue", "p90_ctx"))
for t in tiers:
    rs = [r for r in recs if str(r.get("tier_label")) == t]
    n = len(rs)
    peaks = sorted((r.get("peak_context") or {}).get("implementer") or 0 for r in rs)
    print("%-9s %6d %8.0f%% %7.2f %10.2f %10d" % (
        t, n, 100.0 * sum(1 for r in rs if r.get("tier_final") != r.get("tier_label")) / n,  # escalated: ended on another tier
        sum(r.get("review_rounds") or 0 for r in rs) / n,
        sum((r.get("cost_usd") or {}).get("total") or 0 for r in rs) / n,
        peaks[math.ceil(0.9 * n) - 1]))  # nearest-rank p90
PY
