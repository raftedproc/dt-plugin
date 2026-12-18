#!/usr/bin/env bash
# Static and functional checks for the bench harness. No stand and no load.
#
# Covers: bash -n, Python syntax, --help/exit codes, --dry-run argument
# handling, the summarizer on deterministic fixtures (current and legacy plugin
# variable names, empty preferred/empty-only columns, failed executions
# excluded, partial runs listed with a reason), the scenario order of
# run_proxysql.sh, the CDC gates against the source binlog head, the release
# event, the pre-run stand gate, the SQL digest normalizer, the
# stand lock (owner token on release, endpoint-based name, EPERM and recycled
# PIDs), the fixture-size guard, the reserved ProxySQL rule 90 and the
# label-directory guard, plus two hygiene rules (no hard-coded IPv4 addresses other
# than loopback, the unspecified address and the RFC 5737 documentation ranges,
# no inline database passwords).
set -euo pipefail

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0

pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

expect_rc() { # expected actual what
  if [ "$2" -eq "$1" ]; then
    pass "$3"
  else
    fail "$3 (rc=$2, expected $1)"
  fi
}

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
  case $help_output in
    *'--force-label'*)
      pass "$script documents --force-label"
      ;;
    *)
      fail "$script --help does not document --force-label"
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
case $(bash "$BENCH_DIR/run_cdc_apply.sh" --help) in
  *'--force-fixture'*) pass 'run_cdc_apply.sh documents --force-fixture' ;;
  *) fail 'run_cdc_apply.sh --help does not document --force-fixture' ;;
esac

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
case $dry_output in
  *'run-<n>'*) pass 'run_cdc_apply.sh single-scenario path is exact' ;;
  *) fail 'run_cdc_apply.sh single-scenario path is not exact' ;;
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
set +e
bash "$BENCH_DIR/run_cdc_apply.sh" --label '../escape' --dry-run >/dev/null 2>&1
rc=$?
set -e
expect_rc 2 "$rc" 'run_cdc_apply.sh rejects a path-like --label'
dry_output=$(bash "$BENCH_DIR/run_proxysql.sh" --scenario all --dry-run)
case $dry_output in
  *'hostgroup 30'*)
  pass 'run_proxysql.sh --scenario all --dry-run'
    ;;
  *)
  fail 'run_proxysql.sh --scenario all --dry-run'
    ;;
esac
case $dry_output in
  *'scenarios:   a b c d e '$'\n'*) pass 'run_proxysql.sh --scenario all is a b c d e (f only when named)' ;;
  *) fail 'run_proxysql.sh --scenario all does not expand to a b c d e' ;;
esac
case $dry_output in
  *'odd repeats: a b c d e ; even repeats: e d c b a '*) pass 'run_proxysql.sh reverses the scenario order on every second repeat' ;;
  *) fail 'run_proxysql.sh does not alternate the scenario order' ;;
esac
dry_output=$(bash "$BENCH_DIR/run_proxysql.sh" --scenario c --scenario f --runs 3 --dry-run)
case $dry_output in
  *'scenarios:   c f '*'odd repeats: c f ; even repeats: f c '*'hostgroup 10'*) pass 'run_proxysql.sh --scenario c --scenario f --dry-run' ;;
  *) fail 'run_proxysql.sh --scenario c --scenario f --dry-run' ;;
esac
order_lines=$(bash -c '
set -uo pipefail
SCENARIOS=(a b c)
eval "$(sed -n "/^scenario_order() {/,/^}/p" "$1/run_proxysql.sh")"
for run in 1 2 3 4; do scenario_order "$run" | tr "\n" " "; printf "|"; done
' bash "$BENCH_DIR")
if [ "$order_lines" = 'a b c |c b a |a b c |c b a |' ]; then
  pass 'scenario_order alternates forward and reverse'
else
  fail "scenario_order: $order_lines"
fi
set +e
bash "$BENCH_DIR/run_proxysql.sh" --scenario g --dry-run >/dev/null 2>&1
rc=$?
set -e
expect_rc 2 "$rc" 'run_proxysql.sh rejects an unknown scenario'
case $(bash "$BENCH_DIR/run_proxysql.sh" --help) in
  *'a | b | c | d | e | f | all'*) pass 'run_proxysql.sh documents scenario f' ;;
  *) fail 'run_proxysql.sh --help does not document scenario f' ;;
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
if python3 - "$BENCH_DIR/queries/03_order_by_k.sql" <<'PY'
import pathlib
import sys
lines = [line for line in pathlib.Path(sys.argv[1]).read_text(encoding='utf-8').splitlines()
         if line.strip() and not line.strip().startswith('--')]
raise SystemExit(0 if len(lines) == 1 else 1)
PY
then
  pass '03_order_by_k.sql is one physical statement line (rule 1 matches raw text)'
else
  fail '03_order_by_k.sql spans several lines; ProxySQL rule 1 will not match it'
fi

printf '== sql digest normalizer\n'
canonical=$(python3 "$BENCH_DIR/tools/sql_digest.py" --file "$BENCH_DIR/queries/01_group_by_bucket.sql")
expected='SELECTk%?ASbucket,COUNT(*)ASn_rows,SUM(id)ASsum_idFROMsbtest1GROUPBYbucketORDERBYbucket'
if [ "$canonical" = "$expected" ]; then
  pass 'sql_digest.py canonicalizes a query file'
else
  fail "sql_digest.py canonical form is $canonical"
fi
matched=$(printf '30\t7\tSELECT id,k FROM sbtest1 ORDER BY k LIMIT ?\n10\t2\tSELECT c FROM sbtest4 WHERE id=?\n' \
  | python3 "$BENCH_DIR/tools/sql_digest.py" --match --file "$BENCH_DIR/queries/03_order_by_k.sql")
if [ "$matched" = '30	7' ]; then
  pass 'sql_digest.py matches a digest row regardless of whitespace'
else
  fail "sql_digest.py match output: $matched"
fi
set +e
printf '10\t2\tSELECT c FROM sbtest4 WHERE id=?\n' \
  | python3 "$BENCH_DIR/tools/sql_digest.py" --match --file "$BENCH_DIR/queries/03_order_by_k.sql" >/dev/null
rc=$?
set -e
expect_rc 1 "$rc" 'sql_digest.py exits 1 when no digest row matches'

printf '== stand lock\n'
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bench-smoke.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
lock_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_LOCK_DIR=$2
BENCH_LABEL=smoke
BENCH_COMMAND_LINE=smoke-check
bench_lock_acquire 0
( bench_lock_acquire 0 ) >/dev/null 2>&1
echo $?
bench_lock_release
' bash "$BENCH_DIR" "$TMP/locks")
expect_rc 75 "$lock_rc" 'a second run on the same stand is refused with exit 75'
stale_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_LOCK_DIR=$2
lock=$(bench_lock_file)
mkdir -p "$lock.d"
printf "pid: 999999\nhost: %s\nstarted_at: 2026-01-01T00:00:00Z\nlabel: dead\n" "$(hostname)" >"$lock.d/owner"
bench_lock_acquire 0
echo $?
bench_lock_release
' bash "$BENCH_DIR" "$TMP/locks")
expect_rc 0 "$stale_rc" 'a lock left by a dead process is taken over'
# A --force takeover hands the stand to another process; when the old owner
# finishes, it must not delete the lock the new owner is holding.
takeover_result=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_LOCK_DIR=$2
BENCH_LABEL=first
BENCH_COMMAND_LINE=first
bench_lock_acquire 0 || { echo acquire_failed; exit 9; }
lock=$(bench_lock_file)
# Make the owner look like a run on another controller, which is the only
# state --force is allowed to override.
sed "s/^host: .*/host: other-controller/" "$lock.d/owner" >"$lock.d/owner.new"
mv "$lock.d/owner.new" "$lock.d/owner"
( BENCH_LABEL=second bench_lock_acquire 1 ) || { echo takeover_failed; exit 9; }
bench_lock_release >/dev/null 2>&1 || true
if [ -d "$lock.d" ]; then echo kept; else echo deleted; fi
' bash "$BENCH_DIR" "$TMP/locks")
if [ "$takeover_result" = kept ]; then
  pass 'a forced-over lock survives the old owner release'
else
  fail "the old owner removed the new owner's lock ($takeover_result)"
fi
gate_count=$(find "$TMP/locks" -maxdepth 1 -name '*.gate*' 2>/dev/null | wc -l | tr -d ' ')
expect_rc 0 "$gate_count" 'the lock leaves no .gate file behind'
stale_count=$(find "$TMP/locks" -maxdepth 1 -name '*.stale.*' 2>/dev/null | wc -l | tr -d ' ')
expect_rc 0 "$stale_count" 'the lock leaves no takeover leftovers behind'

# kill -0 reports EPERM exactly like ESRCH: a lock owned by another user (or by
# PID 1) used to look dead and was taken over silently.
mkdir -p "$TMP/locks/owner-perm"
holder_eperm=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
printf "pid: 1\nhost: %s\n" "$(hostname)" > "$2/owner"
bench_lock_holder_state "$2/owner"
' bash "$BENCH_DIR" "$TMP/locks/owner-perm")
if [ "$holder_eperm" = alive ]; then
  pass 'an unkillable (EPERM) owner counts as alive'
else
  fail "an EPERM owner was classified as $holder_eperm"
fi
mkdir -p "$TMP/locks/owner-recycled"
holder_recycled=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
printf "pid: %s\nhost: %s\nprocess_started_at: Mon Jan  1 00:00:00 2001\n" "$$" "$(hostname)" > "$2/owner"
bench_lock_holder_state "$2/owner"
' bash "$BENCH_DIR" "$TMP/locks/owner-recycled")
if [ "$holder_recycled" = dead ]; then
  pass 'a recycled PID with a different start time counts as dead'
else
  fail "a recycled PID was classified as $holder_recycled"
fi

# The lock name has to follow the docker endpoint, not the --context spelling:
# the same daemon reached through --context and through DOCKER_HOST is one
# stand and must yield one lock.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/docker" <<'FAKE_DOCKER'
#!/bin/sh
if [ "$1" = context ] && [ "$2" = inspect ]; then
  printf '%s\n' 'tcp://fake-stand:2376'
  exit 0
fi
exit 1
FAKE_DOCKER
chmod +x "$TMP/bin/docker"
lock_names=$(PATH="$TMP/bin:$PATH" bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_DOCKER_CONTEXT=fake
printf "%s\n" "$(bench_lock_file)"
BENCH_DOCKER_CONTEXT=
DOCKER_HOST=tcp://fake-stand:2376
printf "%s\n" "$(bench_lock_file)"
DOCKER_HOST=tcp://other-stand:2375
printf "%s\n" "$(bench_lock_file)"
' bash "$BENCH_DIR")
name_context=$(printf '%s\n' "$lock_names" | sed -n '1p')
name_host=$(printf '%s\n' "$lock_names" | sed -n '2p')
name_other=$(printf '%s\n' "$lock_names" | sed -n '3p')
if [ "$name_context" = "$name_host" ]; then
  pass 'one daemon addressed by context and by DOCKER_HOST gives one lock'
else
  fail "context and DOCKER_HOST produced different locks: $name_context vs $name_host"
fi
if [ "$name_context" != "$name_other" ]; then
  pass 'a different docker endpoint gives a different lock'
else
  fail "two endpoints share the lock name $name_context"
fi
if printf '%s' "$name_host" | grep -q 'fake-stand'; then
  pass 'the lock name contains the endpoint'
else
  fail "the lock name does not mention the endpoint: $name_host"
fi

printf '== label guard\n'
mkdir -p "$TMP/artifacts/old"
printf 'x\n' >"$TMP/artifacts/old/meta.env"
refuse_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_ARTIFACTS_ROOT=$2
bench_prepare_base_dir "$2/old"
' bash "$BENCH_DIR" "$TMP/artifacts" 2>/dev/null; echo $?)
expect_rc 1 "$refuse_rc" 'a repeated --label without --force-label is refused'
force_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_ARTIFACTS_ROOT=$2
BENCH_FORCE_LABEL=1
bench_prepare_base_dir "$2/old"
' bash "$BENCH_DIR" "$TMP/artifacts" 2>/dev/null; echo $?)
expect_rc 0 "$force_rc" '--force-label replaces the artifact directory'
if [ -d "$TMP/artifacts/old" ] && [ -z "$(ls -A "$TMP/artifacts/old")" ]; then
  pass '--force-label left an empty artifact directory'
else
  fail '--force-label left content in the artifact directory'
fi

printf '== cdc metric fallbacks\n'
picked=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_pending_records\t0\nDuckdb_cdc_received\t5\n"; }
bench_cdc_pick Duckdb_cdc_backlog_records Duckdb_cdc_pending_records
' bash "$BENCH_DIR")
if [ "$picked" = 'Duckdb_cdc_pending_records' ]; then
  pass 'the backlog falls back to Duckdb_cdc_pending_records'
else
  fail "backlog fallback picked: $picked"
fi
picked=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_backlog_records\t3\n"; }
bench_cdc_pick Duckdb_cdc_backlog_records Duckdb_cdc_pending_records
' bash "$BENCH_DIR")
if [ "$picked" = 'Duckdb_cdc_backlog_records' ]; then
  pass 'the backlog prefers Duckdb_cdc_backlog_records when present'
else
  fail "backlog primary picked: $picked"
fi
picked=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_backlog_records\t\nDuckdb_cdc_pending_records\t7\n"; }
bench_cdc_pick_value Duckdb_cdc_backlog_records Duckdb_cdc_pending_records
' bash "$BENCH_DIR")
if [ "$picked" = 'Duckdb_cdc_pending_records' ]; then
  pass 'an empty preferred backlog value falls back to Duckdb_cdc_pending_records'
else
  fail "empty-value fallback picked: $picked"
fi
required=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_applied\t1\nDuckdb_cdc_backlog_records\t\nDuckdb_cdc_pending_records\t7\nDuckdb_cdc_state\tRUNNING\n"; }
bench_cdc_require_metrics >/dev/null 2>&1
printf '%s' "$BENCH_CDC_BACKLOG_NAME"
' bash "$BENCH_DIR")
if [ "$required" = 'Duckdb_cdc_pending_records' ]; then
  pass 'bench_cdc_require_metrics settles on a readable backlog variable'
else
  fail "bench_cdc_require_metrics chose: $required"
fi
empty_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_backlog_records\t\n"; }
bench_cdc_backlog >/dev/null
' bash "$BENCH_DIR" 2>/dev/null; echo $?)
expect_rc 1 "$empty_rc" 'an empty backlog value fails instead of reading as zero'
missing_rc=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_cdc_status() { printf "Duckdb_cdc_state\tRUNNING\n"; }
bench_cdc_backlog >/dev/null
' bash "$BENCH_DIR" 2>/dev/null; echo $?)
expect_rc 1 "$missing_rc" 'a missing backlog variable fails instead of reading as zero'

printf '== cdc gates against the source binlog head\n'
gate_case() {
  STATUS_ROWS=$1 MASTER_ROW=$2 TAIL_ROWS=$3 bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_CDC_BACKLOG_NAME=Duckdb_cdc_backlog_records
BENCH_HEAD_STALL_SECONDS=0
bench_cdc_status() { printf "%b" "$STATUS_ROWS"; }
bench_source_sql() {
  case $1 in
    "SHOW MASTER STATUS") [ -n "$MASTER_ROW" ] || return 1; printf "%b" "$MASTER_ROW" ;;
    *) printf "%b" "$TAIL_ROWS" ;;
  esac
}
sleep() { :; }
rc=0
bench_cdc_wait_caught_up "$3" "$2" >/dev/null 2>&1 || rc=$?
printf "%s %s\n" "$rc" "$BENCH_CDC_GATE"
' bash "$BENCH_DIR" "$4" "$5"
}
gate_expect() {
  local got
  got=$(gate_case "$3" "$4" "$5" "$6" "$7")
  if [ "$got" = "$1" ]; then pass "$2"; else fail "$2 (got '$got', expected '$1')"; fi
}
cdc_rows() {
  printf 'Duckdb_cdc_state\\t%s\\nDuckdb_cdc_backlog_records\\t%s\\nDuckdb_cdc_buffered_records\\t%s\\nDuckdb_cdc_applied\\t%s\\nDuckdb_cdc_received\\t%s\\nDuckdb_cdc_received_file\\t%s\\nDuckdb_cdc_received_position\\t%s\\n' "$@"
}
head_row='bin.000002\t500\t\t\n'
busy_tail='bin.000002\t400\tGtid\t1\t442\tBEGIN GTID 0-1-7\nbin.000002\t442\tXid\t1\t500\tCOMMIT\n'
idle_tail='bin.000002\t400\tBinlog_checkpoint\t1\t500\tbin.000002\n'
gate_expect '0 head' 'caught up: reader at the source head and applied == received' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000002 500)" "$head_row" '' applied 5
gate_expect '1 timeout' 'backlog 0 is not caught up while the reader is behind the source head' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000002 400)" "$head_row" "$busy_tail" applied 0
gate_expect '2 stalled' 'a reader that stays behind the head with nothing moving is reported as stalled' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000002 400)" "$head_row" "$busy_tail" applied 5
gate_expect '0 tail' 'a head that is ahead only by events without a transaction counts as reached' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000002 400)" "$head_row" "$idle_tail" applied 5
gate_expect '1 timeout' 'a reader in an older binlog file is behind' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000001 900)" "$head_row" "$idle_tail" applied 0
gate_expect '1 timeout' 'reader at the head with records still to apply is not caught up' \
  "$(cdc_rows RUNNING 3 0 7 10 bin.000002 500)" "$head_row" '' applied 0
gate_expect '1 timeout' 'reader at the head with a non-empty buffer is not caught up' \
  "$(cdc_rows RUNNING 0 4 10 10 bin.000002 500)" "$head_row" '' applied 0
gate_expect '0 head' 'settle under hold: reader at the head, backlog waiting in the spool' \
  "$(cdc_rows RUNNING 900 0 10 910 bin.000002 500)" "$head_row" '' received 5
gate_expect '1 timeout' 'settle under hold: two equal backlog readings are not enough while the reader is behind' \
  "$(cdc_rows RUNNING 900 0 10 910 bin.000002 400)" "$head_row" "$busy_tail" received 0
gate_expect '0 unverified' 'without position variables the gate falls back to quiet counters and says so' \
  'Duckdb_cdc_state\tRUNNING\nDuckdb_cdc_backlog_records\t0\nDuckdb_cdc_applied\t10\n' "$head_row" '' applied 5
gate_expect '0 unverified' 'without a readable source head the gate falls back to quiet counters and says so' \
  "$(cdc_rows RUNNING 0 0 10 10 bin.000002 500)" '' '' applied 5

printf '== release event\n'
release_case() {
  bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_RUN_DIR=$2
mkdir -p "$BENCH_RUN_DIR"
: >"$BENCH_RUN_DIR/events.jsonl"
: >"$BENCH_RUN_DIR/clock"
bench_event_time() {
  if [ -s "$BENCH_RUN_DIR/clock" ]; then echo 100.400000; else echo tick >"$BENCH_RUN_DIR/clock"; echo 100.000000; fi
}
bench_replica_sql() { printf "%s\n" "$SERVER_CLOCK"; }
bench_cdc_setting() { echo OFF; }
bench_cdc_release_hold >/dev/null 2>&1 || echo failed
python3 - "$BENCH_RUN_DIR/events.jsonl" <<PY
import json, sys
events = [json.loads(line) for line in open(sys.argv[1])]
print(" ".join("%s=%.2f" % (e["event"], e["epoch"]) for e in events))
PY
' bash "$BENCH_DIR" "$2"
}
released=$(SERVER_CLOCK=100.250000 release_case x "$TMP/release-1")
if [ "$released" = 'release_sent=100.00 release=100.25' ]; then
  pass 'release is logged at the moment the SET took effect, after release_sent'
else
  fail "release events: $released"
fi
released=$(SERVER_CLOCK=250.000000 release_case x "$TMP/release-2")
if [ "$released" = 'release_sent=100.00 release=100.40' ]; then
  pass 'a replica clock outside the call is clamped to the moment the SET returned'
else
  fail "release events with a skewed replica clock: $released"
fi

printf '== pre-run stand gate\n'
stand_gate_fail() {
  PRERUN_GATE_LIB=1 bash -c '. "$1/prerun_gate.sh"; stand_gate "$(printf "%b" "$2")" "$(printf "%b" "$3")" >/dev/null; echo "$fail"' bash "$BENCH_DIR" "$1" "$2"
}
healthy_vars='duckdb_cdc_apply_hold\tOFF\nduckdb_cdc_reader_max_tps\t0\n'
gate_status() { printf 'Duckdb_cdc_state\\t%s\\nDuckdb_cdc_backlog_records\\t%s\\nDuckdb_cdc_buffered_records\\t%s\\n' "$@"; }
expect_rc 0 "$(stand_gate_fail "$(gate_status RUNNING 0 0)" "$healthy_vars")" 'pre-run gate passes a running, drained, unthrottled replica'
expect_rc 1 "$(stand_gate_fail "$(gate_status STOPPED 0 0)" "$healthy_vars")" 'pre-run gate fails a STOPPED replica with backlog 0'
expect_rc 1 "$(stand_gate_fail "$(gate_status ERROR 0 0)" "$healthy_vars")" 'pre-run gate fails a replica in ERROR'
expect_rc 1 "$(stand_gate_fail "$(gate_status RUNNING 0 7)" "$healthy_vars")" 'pre-run gate fails on buffered records'
expect_rc 1 "$(stand_gate_fail "$(gate_status RUNNING 0 0)" 'duckdb_cdc_apply_hold\tOFF\nduckdb_cdc_reader_max_tps\t500\n')" 'pre-run gate fails on a reader throttle'
expect_rc 1 "$(stand_gate_fail "$(gate_status RUNNING 0 0)" 'duckdb_cdc_apply_hold\tON\nduckdb_cdc_reader_max_tps\t0\n')" 'pre-run gate fails on apply_hold'

printf '== fixture size guard\n'
verdict_ok=$(bash -c '. "$1/lib/common.sh"; bench_fixture_size_verdict 100000 100000' bash "$BENCH_DIR")
verdict_short=$(bash -c '. "$1/lib/common.sh"; bench_fixture_size_verdict 10000 100000' bash "$BENCH_DIR")
verdict_long=$(bash -c '. "$1/lib/common.sh"; bench_fixture_size_verdict 120000 100000' bash "$BENCH_DIR")
verdict_none=$(bash -c '. "$1/lib/common.sh"; bench_fixture_size_verdict unknown 100000' bash "$BENCH_DIR")
if [ "$verdict_ok|$verdict_short|$verdict_long|$verdict_none" = 'ok|short|long|unknown' ]; then
  pass 'the fixture size verdict separates ok, short, long and unknown'
else
  fail "fixture size verdict: $verdict_ok|$verdict_short|$verdict_long|$verdict_none"
fi
set +e
bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_FIXTURE_ROWS=10000
BENCH_RUN_DIR=$2
mkdir -p "$BENCH_RUN_DIR"
: >"$BENCH_RUN_DIR/meta.env"
bench_check_fixture_size 100000
' bash "$BENCH_DIR" "$TMP/fixture-short" >/dev/null 2>&1
short_rc=$?
set -e
expect_rc 1 "$short_rc" 'a fixture smaller than --table-size stops the run'
long_state=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_FIXTURE_ROWS=120000
BENCH_RUN_DIR=$2
mkdir -p "$BENCH_RUN_DIR"
: >"$BENCH_RUN_DIR/meta.env"
bench_check_fixture_size 100000 >/dev/null 2>&1
printf "%s %s\n" "$BENCH_RUN_STATUS" "$(sed -n "s/^fixture_consistent=//p" "$BENCH_RUN_DIR/meta.env")"
' bash "$BENCH_DIR" "$TMP/fixture-long")
if [ "$long_state" = 'partial 0' ]; then
  pass 'a fixture larger than --table-size makes the run partial and is recorded in meta'
else
  fail "fixture larger than requested: $long_state"
fi

printf '== proxysql rule 90\n'
rule90_active=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_proxy_sql() { printf "90\t1\n"; }
bench_proxy_rule90_state
' bash "$BENCH_DIR")
rule90_inactive=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_proxy_sql() { printf "90\t0\n"; }
bench_proxy_rule90_state
' bash "$BENCH_DIR")
rule90_absent=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_proxy_sql() { :; }
bench_proxy_rule90_state
' bash "$BENCH_DIR")
rule90_unknown=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
bench_proxy_sql() { return 1; }
bench_proxy_rule90_state
' bash "$BENCH_DIR")
if [ "$rule90_active|$rule90_inactive|$rule90_absent|$rule90_unknown" = 'active|inactive|absent|unknown' ]; then
  pass 'the leftover catch-all rule 90 is classified by state'
else
  fail "rule 90 states: $rule90_active|$rule90_inactive|$rule90_absent|$rule90_unknown"
fi
mkdir -p "$TMP/state"
printf '# rule_id\tactive\n1\t1\n' >"$TMP/rules-before.tsv"
snapshot_path=$(bash -c '
set -uo pipefail
. "$1/lib/common.sh"
BENCH_STATE_DIR=$2
bench_proxy_rules_snapshot_persist "$3"
' bash "$BENCH_DIR" "$TMP/state" "$TMP/rules-before.tsv")
if [ -s "$snapshot_path" ] && [ -s "$TMP/state/proxy-rules/before-latest.tsv" ]; then
  pass 'the ProxySQL rule snapshot is kept outside the label directory'
else
  fail "persistent rule snapshot: '$snapshot_path'"
fi
printf '== summarizer fixture (current API names)\n'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/run-1"
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/run-2" --status failed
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
assert abs(run['cdc']['metrics']['measure']['apply_us_per_tx']['mean'] - 200.0) < 1.0
assert abs(run['cdc']['metrics']['measure']['apply_cpu_us_per_tx']['mean'] - 100.0) < 1.0
sysbench = run['sysbench']['measure']['final']
assert abs(sysbench['tps'] - 999.5) < 0.01, sysbench
queries = {(item['target'], item['query']): item for item in run['queries']}
stats = queries[('replica-direct', '01_group_by_bucket')]['stats']
assert stats['n'] == 2.0, stats
assert 100.0 <= stats['median'] <= 110.0, stats
failed = queries[('replica-direct', '04_join_small')]['stats']
assert failed['attempts'] == 2.0, failed
assert failed['errors'] == 1.0, failed
assert failed['n'] == 1.0, failed
assert abs(failed['median'] - 50.0) < 0.01, failed
rollup = json.loads((root / 'summary.json').read_text(encoding='utf-8'))
assert rollup['runs'], rollup
assert rollup['excluded'] == [{'run': 'run-2', 'status': 'failed', 'reason': ''}], rollup['excluded']
assert len(rollup['rollup']) == 1, rollup['rollup']
PY
then
  pass 'fixture numbers (applied rate, failed latency excluded, rollup filtered)'
else
  fail 'fixture numbers'
fi
if grep -q 'Исключённые прогоны' "$TMP/summary.md" && grep -q 'status=failed' "$TMP/summary.md"; then
  pass 'rollup summary names the excluded run'
else
  fail 'rollup summary does not mention the excluded run'
fi

printf '== summarizer metric fallbacks (empty preferred columns)\n'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/empty-preferred/run-1" --empty-preferred
if python3 "$BENCH_DIR/summarize.py" "$TMP/empty-preferred/run-1" >/dev/null; then
  pass 'summarize.py exits 0 when the preferred column is empty'
else
  fail 'summarize.py on the empty-preferred fixture'
fi
if python3 - "$TMP" <<'PY'
import json
import pathlib
import sys

run = json.loads((pathlib.Path(sys.argv[1]) / 'empty-preferred' / 'run-1' / 'summary.json').read_text(encoding='utf-8'))
measure = run['cdc']['metrics']['measure']
assert 'backlog_records' in measure, measure
assert abs(measure['backlog_records']['mean'] - 1.0) < 0.01, measure['backlog_records']
assert 'source_per_s' in measure, measure
assert abs(measure['source_per_s']['mean'] - 1000.0) < 1.0, measure['source_per_s']
warnings = ' '.join(run['warnings'])
assert 'duckdb_cdc_backlog_records' in warnings and 'duckdb_cdc_pending_records' in warnings, warnings
assert 'duckdb_cdc_src_transactions' in warnings and 'duckdb_cdc_received' in warnings, warnings
PY
then
  pass 'an empty preferred column falls back to the populated one, with a warning'
else
  fail 'empty-preferred fallback'
fi

printf '== summarizer metric fallbacks (column present but empty)\n'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/empty-backlog/run-1" --empty-backlog
if python3 "$BENCH_DIR/summarize.py" "$TMP/empty-backlog/run-1" >/dev/null; then
  pass 'summarize.py exits 0 when a column is present but empty'
else
  fail 'summarize.py on the empty-backlog fixture'
fi
if python3 - "$TMP" <<'PY'
import json
import pathlib
import sys

run = json.loads((pathlib.Path(sys.argv[1]) / 'empty-backlog' / 'run-1' / 'summary.json').read_text(encoding='utf-8'))
measure = run['cdc']['metrics']['measure']
assert 'backlog_records' not in measure, measure
assert 'source_per_s' not in measure, measure
warnings = ' '.join(run['warnings'])
assert 'duckdb_cdc_backlog_records but no numeric values' in warnings, warnings
assert 'duckdb_cdc_src_transactions but no numeric values' in warnings, warnings
PY
then
  pass 'a present but empty metric is skipped with a warning instead of vanishing'
else
  fail 'empty-column warning'
fi

printf '== rollup keeps partial runs in the excluded list with a reason\n'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/partial/run-1"
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/partial/run-2" --status partial --reason 'some executions failed on replica-direct'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/partial/run-3" --status failed
if python3 "$BENCH_DIR/summarize.py" "$TMP/partial" >/dev/null; then
  pass 'summarize.py exits 0 on a label with a partial run'
else
  fail 'summarize.py on the partial label'
fi
if grep -q 'status=partial' "$TMP/partial/summary.md" \
  && grep -q 'some executions failed on replica-direct' "$TMP/partial/summary.md" \
  && grep -q 'Внимание: в медианы входят только прогоны' "$TMP/partial/summary.md"; then
  pass 'the rollup names the partial run and its reason'
else
  fail 'the rollup does not explain the excluded partial run'
fi
if python3 - "$TMP" <<'PY'
import json
import pathlib
import sys

rollup = json.loads((pathlib.Path(sys.argv[1]) / 'partial' / 'summary.json').read_text(encoding='utf-8'))
excluded = {item['run']: item for item in rollup['excluded']}
assert excluded['run-2']['status'] == 'partial', excluded
assert excluded['run-2']['reason'] == 'some executions failed on replica-direct', excluded
assert excluded['run-3']['status'] == 'failed', excluded
PY
then
  pass 'summary.json carries the exclusion reason'
else
  fail 'summary.json exclusion reason'
fi

printf '== summarizer fixture (legacy API names)\n'
python3 "$BENCH_DIR/tests/make_fixture.py" "$TMP/legacy/run-1" --legacy
if python3 "$BENCH_DIR/summarize.py" "$TMP/legacy/run-1" >/dev/null; then
  pass 'summarize.py exits 0 on the legacy fixture'
else
  fail 'summarize.py on the legacy fixture'
fi
if python3 - "$TMP" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
run = json.loads((root / 'legacy' / 'run-1' / 'summary.json').read_text(encoding='utf-8'))
measure = run['cdc']['metrics']['measure']
assert abs(measure['source_per_s']['mean'] - 1000.0) < 1.0, measure.get('source_per_s')
assert 'backlog_records' in measure, measure
assert abs(measure['apply_stage_us_per_tx']['mean'] - 200.0) < 1.0, measure.get('apply_stage_us_per_tx')
assert 'apply_cpu_us_per_tx' not in measure, measure
warnings = ' '.join(run['warnings'])
assert 'duckdb_cdc_pending_records' in warnings, warnings
assert 'duckdb_cdc_received' in warnings, warnings
PY
then
  pass 'legacy names fall back to received/pending and the stage metric'
else
  fail 'legacy-name fallback'
fi

printf '== meta writer\n'
printf 'alpha=1\nbeta=two words\n' >"$TMP/meta.env"
if python3 "$BENCH_DIR/tools/write_meta.py" "$TMP/meta.json" "$TMP/meta.env" && grep -q '"beta": "two words"' "$TMP/meta.json"; then
  pass 'write_meta.py'
else
  fail 'write_meta.py'
fi

printf '== hygiene\n'
if grep -RIhoE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$BENCH_DIR" --include='*.sh' --include='*.py' --include='*.sql' 2>/dev/null |
  grep -vE '^(127\.0\.0\.1|0\.0\.0\.0|10\.0\.0\.0|192\.0\.2\.[0-9]+|198\.51\.100\.[0-9]+|203\.0\.113\.[0-9]+)$' | grep -q .; then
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
