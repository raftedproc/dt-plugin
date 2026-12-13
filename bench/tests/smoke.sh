#!/usr/bin/env bash
# Static and functional checks for the bench harness. No stand and no load.
#
# Covers: bash -n, Python syntax, --help/exit codes, --dry-run argument
# handling, the summarizer on a deterministic fixture, and two hygiene rules
# (no hard-coded IPv4 addresses, no inline database passwords).
set -euo pipefail

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0

pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

printf '== bash syntax\n'
while IFS= read -r -d '' file; do
  if ! bash -n "$file"; then
    fail "bash -n $file"
  fi
done < <(find "$BENCH_DIR" -name '*.sh' -print0)
if [ "$FAILED" -eq 0 ]; then pass 'bash -n'; fi

printf '== python syntax\n'
if python3 - "$BENCH_DIR" <<'PY'
import ast
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
bad = 0
for path in sorted(root.rglob('*.py')):
    try:
        ast.parse(path.read_text(encoding='utf-8'), filename=str(path))
    except SyntaxError as exc:
        print('FAIL  python syntax ' + str(path) + ': ' + str(exc))
        bad += 1
sys.exit(1 if bad else 0)
PY
then
  pass 'python syntax'
else
  fail 'python syntax'
fi

printf '== help and argument errors\n'
for script in run_cdc_apply.sh run_proxysql.sh run_queries.sh; do
  help_output=$(bash "$BENCH_DIR/$script" --help)
  case $help_output in
    *'Usage:'*)
    pass "$script --help"
      ;;
    *)
    fail "$script --help"
      ;;
  esac
  set +e
  bash "$BENCH_DIR/$script" --definitely-not-an-option >/dev/null 2>&1
  rc=$?
  set -e
  if [ "$rc" -eq 2 ]; then
    pass "$script rejects an unknown option"
  else
    fail "$script unknown option returned $rc, expected 2"
  fi
done

printf '== dry-run argument handling\n'
dry_output=$(bash "$BENCH_DIR/run_cdc_apply.sh" --scenario live --dry-run)
case $dry_output in
  *'DRY-RUN'*)
  pass 'run_cdc_apply.sh --scenario live --dry-run'
    ;;
  *)
  fail 'run_cdc_apply.sh --scenario live --dry-run'
    ;;
esac
dry_output=$(bash "$BENCH_DIR/run_cdc_apply.sh" --scenario all --runs 3 --pace 50000 --dry-run)
case $dry_output in
  *'paced'*)
  pass 'run_cdc_apply.sh --scenario all --dry-run'
    ;;
  *)
  fail 'run_cdc_apply.sh --scenario all --dry-run'
    ;;
esac
set +e
bash "$BENCH_DIR/run_cdc_apply.sh" --scenario bogus --dry-run >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -eq 2 ]; then pass 'run_cdc_apply.sh rejects an unknown scenario'; else fail "unknown scenario returned $rc, expected 2"; fi
dry_output=$(bash "$BENCH_DIR/run_proxysql.sh" --scenario all --dry-run)
case $dry_output in
  *'hostgroup 30'*)
  pass 'run_proxysql.sh --scenario all --dry-run'
    ;;
  *)
  fail 'run_proxysql.sh --scenario all --dry-run'
    ;;
esac
dry_output=$(bash "$BENCH_DIR/run_queries.sh" --target replica --repeats 2 --dry-run)
case $dry_output in
  *'DRY-RUN'*)
  pass 'run_queries.sh --target replica --dry-run'
    ;;
  *)
  fail 'run_queries.sh --target replica --dry-run'
    ;;
esac
set +e
bash "$BENCH_DIR/run_queries.sh" --target not-a-target --dry-run >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -eq 2 ]; then pass 'run_queries.sh rejects an unknown target'; else fail "unknown target returned $rc, expected 2"; fi

printf '== query set\n'
query_count=$(find "$BENCH_DIR/queries" -name '*.sql' | wc -l | tr -d ' ')
if [ "$query_count" -ge 6 ] && [ "$query_count" -le 8 ]; then
  pass "$query_count query files"
else
  fail "$query_count query files, expected 6-8"
fi
for file in "$BENCH_DIR"/queries/*.sql; do
  if ! grep -qi 'FROM sbtest' "$file"; then
    fail "$file does not query an sbtest table"
  fi
done

printf '== summarizer fixture\n'
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bench-smoke.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/run-1"
if python3 "$BENCH_DIR/summarize.py" "$TMP" >/dev/null; then
  pass 'summarize.py exits 0 on the fixture'
else
  fail 'summarize.py on the fixture'
fi
for artifact in run-1/summary.md run-1/summary.csv run-1/summary.json summary.md summary.csv summary.json; do
  if [ ! -s "$TMP/$artifact" ]; then
    fail "missing artifact $artifact"
  fi
done
if grep -q 'применено' "$TMP/run-1/summary.md" && grep -q 'p95' "$TMP/run-1/summary.md"; then
  pass 'summary.md contains the CDC table'
else
  fail 'summary.md content'
fi
if python3 - "$TMP" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
run = json.loads((root / 'run-1' / 'summary.json').read_text(encoding='utf-8'))
applied = run['cdc']['metrics']['measure']['applied_per_s']
assert abs(applied['mean'] - 1000.0) < 1.0, applied
assert abs(applied['p95'] - 1000.0) < 1.0, applied
sysbench = run['sysbench']['measure']['final']
assert abs(sysbench['tps'] - 999.5) < 0.01, sysbench
queries = {(item['target'], item['query']): item for item in run['queries']}
stats = queries[('replica-direct', '01_group_by_bucket')]['stats']
assert stats['n'] == 2.0, stats
assert 100.0 <= stats['median'] <= 110.0, stats
rollup = json.loads((root / 'summary.json').read_text(encoding='utf-8'))
assert rollup['runs'], rollup
PY
then
  pass 'fixture numbers (applied rate, sysbench TPS, query stats)'
else
  fail 'fixture numbers'
fi

printf '== meta writer\n'
printf 'alpha=1\nbeta=two words\n' >"$TMP/meta.env"
if python3 "$BENCH_DIR/tools/write_meta.py" "$TMP/meta.json" "$TMP/meta.env" && grep -q '"beta": "two words"' "$TMP/meta.json"; then
  pass 'write_meta.py'
else
  fail 'write_meta.py'
fi

printf '== hygiene\n'
if grep -RInE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$BENCH_DIR" --include='*.sh' --include='*.py' --include='*.sql' >/dev/null 2>&1; then
  fail 'hard-coded IPv4 address in bench code'
else
  pass 'no hard-coded IPv4 addresses'
fi
if grep -RIn -- '--mysql-password=' "$BENCH_DIR" --include='*.sh' >/dev/null 2>&1; then
  fail 'inline --mysql-password in bench code'
else
  pass 'no inline database password arguments'
fi
if [ -s "$BENCH_DIR/README.md" ]; then pass 'README.md exists'; else fail 'README.md is missing'; fi

printf '\n'
if [ "$FAILED" -ne 0 ]; then
  printf '== FAIL: %s check(s) failed ==\n' "$FAILED"
  exit 1
fi
printf '== OK: bench harness smoke checks passed ==\n'
