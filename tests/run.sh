#!/usr/bin/env bash
# Run every tests/*.test.sh; exit non-zero if any fails.
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0; ran=0
for t in tests/*.test.sh; do
  [ -e "$t" ] || continue
  ran=$((ran+1))
  if bash "$t"; then echo "PASS $t"; else echo "FAIL $t"; fail=1; fi
done
echo "ran=$ran fail=$fail"
exit $fail
