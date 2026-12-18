#!/usr/bin/env bash
# test_infra-refs.sh — every `$INFRA/<script>` a workflow script calls exists in infra's scripts,
# so deleting or renaming an infra script cannot leave a live caller behind (the tier-module
# redesign deleted twelve of them).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
pass=0; fail=0
# shellcheck disable=SC2016  # a literal $INFRA is the pattern
refs="$(grep -ohE '\$INFRA/[A-Za-z0-9._-]+' "$ROOT"/plugins/workflow/scripts/*.sh | sort -u)"
[ -n "$refs" ] || { echo "  FAIL: found no \$INFRA references at all"; exit 1; }
for r in $refs; do
    f="${r#\$INFRA/}"
    if [ -f "$ROOT/plugins/infra/scripts/$f" ]; then pass=$((pass+1)); else echo "  FAIL: $r is called but plugins/infra/scripts/$f does not exist"; fail=$((fail+1)); fi
done
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
