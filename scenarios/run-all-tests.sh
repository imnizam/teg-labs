#!/usr/bin/env bash
# Run every scenario's test.sh in order and print a summary table.
# Assumes all scenarios are deployed (see each scenario README).
# Each test shows the commands it runs and their output; QUIET=1 shows only PASS/FAIL.
set -uo pipefail
cd "$(dirname "$0")"
declare -a ROWS
LOG=$(mktemp); trap 'rm -f "$LOG"' EXIT
for t in [0-9][0-9]-*/test.sh; do
  d=$(dirname "$t")
  printf '\n\033[1;34m===== %s =====\033[0m\n' "$d"
  "$t" 2>&1 | tee "$LOG"
  ROWS+=("$(printf '%-40s %s' "$d" "$(tail -1 "$LOG")")")
done
printf '\n\033[1mSummary\033[0m\n'; printf '%s\n' "${ROWS[@]}"
