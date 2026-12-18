#!/usr/bin/env bash
# Unit tests for the bench statistics helpers: bench/analyze_stages.py and
# bench/paired_ab.py (samples.csv parsing, bootstrap confidence interval, paired
# permutation test, effect summaries), the window arithmetic of
# bench/summarize.py (exact window edges, end of a drain) and the commit-age
# percentiles of mysql-test/duckdb/speed-bench/drain.py. Standard library
# Python only: no stand, no docker, no network, no load.
#
#   ./tests/bench_python.sh
#   SMOKE_PYTHON=python3.12 ./tests/bench_python.sh
#
# The test cases live in tests/bench_stats_test.py; this wrapper only picks the
# interpreter, applies a timeout and turns every case into a smoke-table row.
# Under tests/smoke.sh the rows go into the combined table (suite bench_python).
set -uo pipefail

SMOKE_SUITE=bench_python
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

TIMEOUT=${SMOKE_BENCH_PY_TIMEOUT:-120}
TEST_FILE=$SMOKE_TESTS_DIR/bench_stats_test.py
MODULES=(
  "$SMOKE_ROOT/bench/analyze_stages.py"
  "$SMOKE_ROOT/bench/paired_ab.py"
  "$SMOKE_ROOT/bench/summarize.py"
)

banner "bench_python: analyze_stages.py, paired_ab.py and summarize.py unit tests"

# The modules are part of the scope: without them the tests cannot say anything,
# so this is a SKIP in a trimmed work tree and a FAIL when the file is gone from
# the repository itself. The CI checkout always has both.
missing=
for module in "${MODULES[@]}"; do
  [ -f "$module" ] || missing="$missing ${module#"$SMOKE_ROOT"/}"
done
if [ -n "$missing" ]; then
  report SKIP bench_python:modules "not in this work tree:$missing"
  finish
  exit $?
fi

if [ ! -f "$TEST_FILE" ]; then
  report FAIL bench_python:tests "tests/bench_stats_test.py is missing"
  finish
  exit $?
fi

# Any python3 >= 3.8 works: the tests import nothing outside the standard
# library, so there is no PyYAML/pytest requirement here.
pick_python() {
  local candidate
  for candidate in ${SMOKE_PYTHON:-} python3 python3.14 python3.13 python3.12 \
                   python3.11 python3.10 python; do
    [ -n "$candidate" ] || continue
    command -v "$candidate" >/dev/null 2>&1 || continue
    if "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' \
        >/dev/null 2>&1; then
      command -v "$candidate"
      return 0
    fi
  done
  return 1
}

py=$(pick_python) || {
  report SKIP bench_python:python "no python3 >= 3.8 in PATH"
  finish
  exit $?
}
say "-- bench_python: $TEST_FILE ($py)"

work=$(make_tmpdir) || {
  report FAIL bench_python:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

log=$work/bench_stats.log
run_capture "$log" "$TIMEOUT" "$py" "$TEST_FILE"
rc=$?

rows=0
failed=0
while IFS= read -r line; do
  case $line in
    'PASS '*)
      report PASS "bench_python:${line#PASS }"
      rows=$((rows + 1))
      ;;
    'FAIL '*)
      detail=${line#*:: }
      name=${line#FAIL }
      name=${name%% :: *}
      report FAIL "bench_python:$name" "$detail"
      rows=$((rows + 1))
      failed=$((failed + 1))
      ;;
  esac
done < "$log"

if [ "$rows" -eq 0 ]; then
  if is_timeout "$rc"; then
    report FAIL bench_python:runner "the unit test run timed out after ${TIMEOUT}s"
  else
    report FAIL bench_python:runner "no result rows (exit $rc): $(error_line "$log")"
  fi
elif [ "$failed" -eq 0 ] && [ "$rc" -ne 0 ]; then
  report FAIL bench_python:runner \
    "the runner exited $rc without a FAIL row: $(error_line "$log")"
fi

if [ "$failed" -gt 0 ]; then
  show_log "$log"
fi

finish
exit $?
