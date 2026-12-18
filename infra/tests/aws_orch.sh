#!/usr/bin/env bash
set -uo pipefail

SMOKE_SUITE=aws_orch
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

banner "aws_orch: bench/aws static checks"

script=$SMOKE_ROOT/bench/aws/tests/static.sh
if [ ! -f "$script" ]; then
  report SKIP aws_orch:static "bench/aws/tests/static.sh is not in this work tree"
  finish
  exit $?
fi

out=$(bash "$script" 2>&1)
rc=$?
printf '%s\n' "$out" | while IFS= read -r line; do
  case $line in
    PASS*) ;;
    FAIL*) printf '%s\n' "$line" >&2 ;;
  esac
done
if [ "$rc" -eq 0 ]; then
  report PASS aws_orch:static "$(printf '%s\n' "$out" | grep -c '^PASS') checks"
else
  report FAIL aws_orch:static "$(printf '%s\n' "$out" | grep '^FAIL' | head -3 | tr '\n' ';')"
fi
finish
exit $?
