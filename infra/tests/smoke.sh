#!/usr/bin/env bash
# Main entry point: run every check suite and print one PASS/FAIL/SKIP table.
#
#   ./tests/smoke.sh                 # all suites
#   ./tests/smoke.sh tf yaml         # selected suites only
#
# Exit status: 0 when no check failed (SKIP is fine), 1 when at least one
# check failed, 2 on a usage error.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

ALL_SUITES="tf ansible yaml compose secrets bench_python aws_orch ci-workflow"

SUITES=""
for arg in "$@"; do
  s=$(basename "$arg" .sh)
  case " $ALL_SUITES " in
    *" $s "*) SUITES="$SUITES $s" ;;
    *)
      printf 'smoke: unknown suite %s (known: %s)\n' "$s" "$ALL_SUITES" >&2
      exit 2
      ;;
  esac
done
[ -n "$SUITES" ] || SUITES=$ALL_SUITES

work=$(make_tmpdir) || {
  printf 'smoke: cannot create a temporary directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

results=$work/results.tsv
: > "$results"
timings=$work/timings.tsv
: > "$timings"

printf 'CDC bench infra smoke tests\n'
printf 'repo:    %s\n' "$(repo_info)"
printf 'started: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"

use_color=0
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  use_color=1
fi
c_of() {
  [ "$use_color" -eq 1 ] || return 0
  case "$1" in
    PASS) printf '\033[32m' ;;
    FAIL) printf '\033[31m' ;;
    SKIP) printf '\033[33m' ;;
  esac
}
r_of() {
  if [ "$use_color" -eq 1 ]; then
    printf '\033[0m'
  fi
}

for suite in $SUITES; do
  script=$HERE/$suite.sh
  printf '\n== %s\n' "$suite"
  if [ ! -f "$script" ]; then
    printf 'FAIL\t%s\t%s\t%s\n' "$suite" "suite:missing" "tests/$suite.sh is missing" >> "$results"
    continue
  fi
  before=$(wc -l < "$results" | tr -d ' ')
  start=$(date +%s)
  SMOKE_RESULTS=$results SMOKE_VERBOSE=${SMOKE_VERBOSE:-0} bash "$script"
  rc=$?
  end=$(date +%s)
  after=$(wc -l < "$results" | tr -d ' ')
  if [ "$after" -eq "$before" ]; then
    if [ "$rc" -eq 77 ]; then
      printf 'SKIP\t%s\t%s\t%s\n' "$suite" "suite:skipped" "no applicable checks (exit 77)" >> "$results"
    else
      printf 'FAIL\t%s\t%s\t%s\n' "$suite" "suite:crash" "no checks reported (exit $rc)" >> "$results"
    fi
  elif [ "$rc" -ne 0 ] && [ "$rc" -ne 77 ]; then
    failed=$(tail -n +$((before + 1)) "$results" | grep -c '^FAIL')
    if [ "$failed" -eq 0 ]; then
      printf 'note: %s exited %s without FAIL rows\n' "$suite" "$rc" >&2
    fi
  fi
  printf '%s\t%s\n' "$suite" "$((end - start))" >> "$timings"
done

# --- combined table --------------------------------------------------------
w_suite=5
w_check=5
rows=0
p=0
f=0
s=0
while IFS=$'\t' read -r st su ck dt; do
  rows=$((rows + 1))
  case "$st" in
    PASS) p=$((p + 1)) ;;
    FAIL) f=$((f + 1)) ;;
    SKIP) s=$((s + 1)) ;;
  esac
  if [ ${#su} -gt $w_suite ]; then w_suite=${#su}; fi
  if [ ${#ck} -gt $w_check ]; then w_check=${#ck}; fi
done < "$results"

printf '\n'
printf '%-6s  %-*s  %-*s  %s\n' "RESULT" "$w_suite" "SUITE" "$w_check" "CHECK" "DETAIL"
printf '%s\n' "----------------------------------------------------------------------------------------"
while IFS=$'\t' read -r st su ck dt; do
  printf '%s%-6s%s  %-*s  %-*s  %s\n' "$(c_of "$st")" "$st" "$(r_of)" "$w_suite" "$su" "$w_check" "$ck" "$dt"
done < "$results"

# --- per-suite summary -----------------------------------------------------
printf '\n%-10s %5s %5s %5s %6s\n' "SUMMARY" "PASS" "FAIL" "SKIP" "TIME"
total_time=0
for suite in $SUITES; do
  counts=$(awk -F'\t' -v s="$suite" '$2 == s { if ($1 == "PASS") p++; else if ($1 == "FAIL") f++; else k++ } END { printf "%d %d %d", p + 0, f + 0, k + 0 }' "$results")
  read -r sp sf ss <<< "$counts"
  stime=$(awk -F'\t' -v s="$suite" '$1 == s { print $2 }' "$timings")
  [ -n "$stime" ] || stime=0
  total_time=$((total_time + stime))
  printf '%-10s %5d %5d %5d %5ds\n' "$suite" "$sp" "$sf" "$ss" "$stime"
done
printf '%s\n' "----------------------------------------------------------------------------------------"
printf '%-10s %5d %5d %5d %5ds\n' "TOTAL" "$p" "$f" "$s" "$total_time"

if [ "$f" -gt 0 ]; then
  printf '\nsmoke: %d passed, %d failed, %d skipped\n' "$p" "$f" "$s"
  printf 'details: run tests/<suite>.sh directly, or SMOKE_VERBOSE=1 tests/smoke.sh\n'
  exit 1
fi
printf '\nsmoke: %d passed, %d failed, %d skipped - OK\n' "$p" "$f" "$s"
exit 0
