#!/usr/bin/env bash
#
# Tests for scripts/run-stats.sh — the read-only per-tier summary of run-issue.sh's telemetry
# (docs/tier-modules.md § Telemetry): issues, escalation rate, mean review rounds, $ per issue
# and p90 implementer peak context, filtered by --repo / --since / --prd.
#
# Run: bash plugins/workflow/tests/test_run-stats.sh   (non-zero if any fail)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATS="$(cd "$SCRIPT_DIR/.." && pwd)/scripts/run-stats.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

pass=0; fail=0
ok() { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; }
assert_equals()       { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want '$3' got '$2')"; fi; }
assert_contains()     { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 (missing '$3' in: $2)" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) no "$1 (unexpected '$3')" ;; *) ok "$1" ;; esac; }

export ORCH_STATS_FILE="$WORK/stats.jsonl" HOME="$WORK/home"
# rec <repo> <ts> <prd> <tier_label> <escalated 0|1> <rounds> <total $> <implementer peak> — an escalated
# record ends on complex; a complex one with e=1 is a complex failure, ledgered but not escalated.
rec() {
    jq -cn --arg r "$1" --arg ts "$2" --argjson p "$3" --arg t "$4" --argjson e "$5" --argjson n "$6" \
        --argjson c "$7" --argjson k "$8" \
        '{ts:$ts, repo:$r, run:"r1", issue:1, prd:$p, tier_label:$t, tier_final:(if $e == 1 then "complex" else $t end), status:"done",
          escalations:(if $e == 1 then [{from:$t, reason:"review-cap"}] else [] end), review_rounds:$n,
          cost_usd:{total:$c}, peak_context:{implementer:$k}}' >>"$ORCH_STATS_FILE"
}
row() { printf '%s\n' "$1" | awk -v t="$2" '$1 == t { $1 = $1; print }'; }   # row <output> <tier>, single-spaced

# ten trivial issues, peaks 1000..10000: p90 (nearest rank) is 9000
for i in 1 2 3 4 5 6 7 8 9 10; do
    rec a/b 2026-12-0"$(( i % 9 + 1 ))"T00:00:00Z 5 trivial "$(( i <= 3 ))" 1 0.5 "$(( i * 1000 ))"
done
rec a/b 2026-12-10T00:00:00Z 6 standard 0 2 1.0 50000
rec a/b 2026-12-12T00:00:00Z 6 standard 1 3 2.0 70000
rec c/d 2026-11-01T00:00:00Z 7 complex 0 1 4.0 200000
rec c/d 2026-11-02T00:00:00Z 7 complex 1 2 2.0 100000
echo 'not json' >>"$ORCH_STATS_FILE"
SUM="$(cksum <"$ORCH_STATS_FILE")"

echo "test 1: per-tier summary over everything"
OUT="$(bash "$STATS")"; RC=$?
assert_equals "exit 0" "$RC" "0"
assert_contains "has a header" "$OUT" "tier"
assert_equals "trivial row" "$(row "$OUT" trivial)" "trivial 10 30% 1.00 0.50 9000"
assert_equals "standard row" "$(row "$OUT" standard)" "standard 2 50% 2.50 1.50 70000"
assert_equals "complex row: a complex failure is not an escalation" "$(row "$OUT" complex)" "complex 2 0% 1.50 3.00 200000"
assert_equals "tiers in routing order" "$(printf '%s\n' "$OUT" | awk 'NR > 1 { printf "%s ", $1 }')" "trivial standard complex "
assert_equals "read-only" "$(cksum <"$ORCH_STATS_FILE")" "$SUM"

echo "test 2: filters"
OUT="$(bash "$STATS" --repo c/d)"
assert_contains "--repo keeps its tier" "$OUT" "complex"
assert_not_contains "--repo drops others" "$OUT" "trivial"
OUT="$(bash "$STATS" --since 2026-12-10)"
assert_equals "--since keeps the day itself and later" "$(row "$OUT" standard | awk '{print $2}')" "2"
assert_not_contains "--since drops earlier" "$OUT" "trivial"
OUT="$(bash "$STATS" --prd 6)"
assert_contains "--prd keeps its slices" "$OUT" "standard"
assert_not_contains "--prd drops other PRDs" "$OUT" "complex"
OUT="$(bash "$STATS" --repo a/b --prd 5)"
assert_equals "filters combine" "$(printf '%s\n' "$OUT" | awk 'NR > 1 { printf "%s ", $1 }')" "trivial "

echo "test 3: nothing to report, and bad usage"
OUT="$(bash "$STATS" --repo nobody/none)"; RC=$?
assert_equals "no match exits 0" "$RC" "0"
assert_contains "and says so" "$OUT" "no telemetry"
OUT="$(ORCH_STATS_FILE="$WORK/missing.jsonl" bash "$STATS")"; RC=$?
assert_equals "missing file exits 0" "$RC" "0"
assert_contains "and says so" "$OUT" "no telemetry"
bash "$STATS" --bogus >/dev/null 2>&1; RC=$?
assert_equals "unknown flag fails" "$([ "$RC" -ne 0 ] && echo nonzero)" "nonzero"

echo "test 4: end-run.sh does not print run stats"
if grep -q 'run-stats' "$SCRIPT_DIR/../scripts/end-run.sh"; then no "end-run.sh calls run-stats.sh"; else ok "end-run.sh leaves run-stats.sh alone"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
