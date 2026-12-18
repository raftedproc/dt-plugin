#!/usr/bin/env bash
# Analytical query runner: one endpoint, bench/queries/*.sql, CSV + summary.
#
# Targets:
#   replica   DuckDB engine on the replica, direct connection
#   source    plain InnoDB MariaDB on the source, direct connection
#   proxysql  through ProxySQL on port 6033 (whatever the active rules route;
#             the actual hostgroups of the probe are recorded in meta.json)
#
# The query runner inside the client container performs a warmup pass, then
# REPEATS measurement passes, and records every execution in queries-<target>.csv.
# A run with query errors completes with status "partial" and exit code 3, and
# failed executions never enter the latency statistics.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

BENCH_ORIGINAL_ARGS=("$@")

TARGET=replica
LABEL=
REPEATS=5
WARMUP=1
CONCURRENCY=1
DURATION=0
QUERIES=
HOST_OVERRIDE=
PORT_OVERRIDE=
CONTEXT=
ENV_FILE=
ARTIFACTS=
NO_SUMMARY=0
FINAL_RC=0
RUN_META_READY=0
OUT_DIR=

usage() {
  cat <<'EOF'
Usage: run_queries.sh [options]

Run the analytical queries in bench/queries/*.sql against one endpoint.

Options:
  --target NAME       replica | source | proxysql (default: replica)
  --label NAME        artifact directory name, letters/digits/._- only
                      (default: queries-<target>-<timestamp>); an existing
                      non-empty directory is refused unless --force-label
  --force-label       replace an existing artifact directory with this label
  --repeats N         measurement passes over the query set (default: 5)
  --warmup N          warmup passes excluded from the report (default: 1)
  --concurrency N     parallel query workers (default: 1)
  --duration SEC      soft time cap for the measurement (default: 0, no cap)
  --queries LIST      comma separated file stems, e.g. 01_group_by_bucket,03_order_by_k
  --host HOST         override the endpoint host (default: replica/source/proxysql)
  --port PORT         override the endpoint port (default: 3306 or 6033)
  --artifacts DIR     artifact root (default: local/artifacts/bench)
  --env-file FILE     stand credentials (default: local/.env)
  --context NAME      docker context (default: DOCKER_CONTEXT or local docker)
  --no-summary        do not run summarize.py (used by composite runners)
  --dry-run           print the plan and exit without touching the stand
  --force             take over a lock whose owner cannot be verified on this
                      host (a live run is never overridden)
  -h, --help          show this help

Output: <artifacts>/<label>/ with meta.json, queries-<target>.csv,
        events.jsonl, summary.md, summary.csv and summary.json.

Exit codes:
  0   every execution succeeded (status "ok")
  1   the query set failed (status "failed")
  2   usage error
  3   some executions failed (status "partial"); their latency is excluded
      from the statistics and the error count is reported
  75  another harness process holds the stand lock
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    --target) [ $# -ge 2 ] || bench_usage_error '--target needs a value'; TARGET=$2; shift ;;
    --label) [ $# -ge 2 ] || bench_usage_error '--label needs a value'; LABEL=$2; shift ;;
    --repeats) [ $# -ge 2 ] || bench_usage_error '--repeats needs a value'; REPEATS=$2; shift ;;
    --warmup) [ $# -ge 2 ] || bench_usage_error '--warmup needs a value'; WARMUP=$2; shift ;;
    --concurrency) [ $# -ge 2 ] || bench_usage_error '--concurrency needs a value'; CONCURRENCY=$2; shift ;;
    --duration) [ $# -ge 2 ] || bench_usage_error '--duration needs a value'; DURATION=$2; shift ;;
    --queries) [ $# -ge 2 ] || bench_usage_error '--queries needs a value'; QUERIES=$2; shift ;;
    --host) [ $# -ge 2 ] || bench_usage_error '--host needs a value'; HOST_OVERRIDE=$2; shift ;;
    --port) [ $# -ge 2 ] || bench_usage_error '--port needs a value'; PORT_OVERRIDE=$2; shift ;;
    --artifacts) [ $# -ge 2 ] || bench_usage_error '--artifacts needs a value'; ARTIFACTS=$2; shift ;;
    --env-file) [ $# -ge 2 ] || bench_usage_error '--env-file needs a value'; ENV_FILE=$2; shift ;;
    --context) [ $# -ge 2 ] || bench_usage_error '--context needs a value'; CONTEXT=$2; shift ;;
    --no-summary) NO_SUMMARY=1 ;;
    --force) BENCH_FORCE_LOCK=1 ;;
    --force-label) BENCH_FORCE_LABEL=1 ;;
    --dry-run) BENCH_DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) bench_usage_error "unknown argument: $1" ;;
  esac
  shift
done

bench_set_context "$CONTEXT"
if [ -n "$ENV_FILE" ]; then BENCH_ENV_FILE=$ENV_FILE; fi
if [ -n "$ARTIFACTS" ]; then BENCH_ARTIFACTS_ROOT=$ARTIFACTS; fi
bench_require_choice "$TARGET" --target replica source proxysql
bench_require_positive "$REPEATS" --repeats
bench_require_uint "$WARMUP" --warmup
bench_require_positive "$CONCURRENCY" --concurrency
bench_require_uint "$DURATION" --duration

case $TARGET in
  replica)
    HOST=${HOST_OVERRIDE:-replica}
    PORT=${PORT_OVERRIDE:-$BENCH_REPLICA_PORT}
    ENGINE=DuckDB
    ERRLABEL=duckdb
    ;;
  source)
    HOST=${HOST_OVERRIDE:-source}
    PORT=${PORT_OVERRIDE:-$BENCH_SOURCE_PORT}
    ENGINE=InnoDB
    ERRLABEL=innodb
    ;;
  proxysql)
    HOST=${HOST_OVERRIDE:-proxysql}
    PORT=${PORT_OVERRIDE:-$BENCH_PROXY_PORT}
    ENGINE=
    ERRLABEL=proxysql
    ;;
esac

print_plan() {
  cat <<EOF
DRY-RUN: no container is touched.
target:      $TARGET ($HOST:$PORT, engine=${ENGINE:-routed})
label:       ${LABEL:-queries-$TARGET-<timestamp>}
artifacts:   $BENCH_ARTIFACTS_ROOT
env file:    $BENCH_ENV_FILE
queries:     ${QUERIES:-all files in bench/queries}
phases:      prepare (endpoint and table check) -> warmup $WARMUP pass(es) -> measure $REPEATS pass(es) -> collect
concurrency: $CONCURRENCY, duration cap: ${DURATION}s
output:      <artifacts>/<label>/queries-$TARGET.csv and summary.md
errors:      a partial run exits 3 and is written with status "partial";
             failed executions are counted but excluded from the latencies
lock:        one harness run per stand; a second invocation exits 75
EOF
}

if [ "$BENCH_DRY_RUN" -eq 1 ]; then
  print_plan
  exit 0
fi

# The label and the stand lock come before anything that talks to the stand.
# The preflight below runs real queries (for --target proxysql one of them is
# routed to the DuckDB replica), so a second invocation that only wanted to
# learn that the stand is busy must not add them to another run's measurement.
if [ -z "$LABEL" ]; then LABEL="queries-$TARGET-$(date +%Y%m%d-%H%M%S)"; fi
bench_validate_label "$LABEL"
OUT_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"
BENCH_LABEL=$LABEL
bench_set_command "${BENCH_ORIGINAL_ARGS[@]+"${BENCH_ORIGINAL_ARGS[@]}"}"
bench_lock_acquire "$BENCH_FORCE_LOCK"

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  bench_remote_cleanup || true
  if [ "${RUN_META_READY:-0}" -eq 1 ] && [ -n "${OUT_DIR:-}" ] && [ -d "$OUT_DIR" ]; then
    bench_meta_set finished_at "$(bench_iso_utc)"
    bench_meta_set status "$(bench_status_from_rc "$rc")"
    bench_meta_flush || true
  fi
  bench_lock_release || true
  exit "$rc"
}
trap cleanup EXIT INT TERM

# The artifact directory is created right after the lock (as in the other two
# runners): a repeated --label is refused without touching the stand, and the
# preflight log already lands in run.log.
bench_prepare_base_dir "$OUT_DIR"
mkdir -p "$OUT_DIR"
BENCH_RUN_DIR=$OUT_DIR
: >"$BENCH_RUN_DIR/meta.env"
RUN_META_READY=1
bench_event_reset

if [ "$TARGET" = proxysql ]; then
  bench_load_env db proxy
else
  bench_load_env db
fi
case $TARGET in
  replica) bench_require_stand replica client ;;
  source) bench_require_stand source client ;;
  proxysql) bench_require_stand proxysql client ;;
esac

select_query_files() {
  local file stem
  if [ -z "$QUERIES" ]; then
    for file in "$BENCH_DIR"/queries/*.sql; do
      printf '%s\n' "$file"
    done
    return 0
  fi
  for stem in $(printf '%s' "$QUERIES" | tr ',' ' '); do
    case $stem in
      *.sql) stem=${stem%.sql} ;;
    esac
    file="$BENCH_DIR/queries/$stem.sql"
    if [ ! -r "$file" ]; then
      bench_usage_error "unknown query '$stem': no $file"
    fi
    printf '%s\n' "$file"
  done
}

# Every sbtest table referenced by the selected queries must exist on the
# endpoint (S1): a half-restored snapshot would otherwise 'work' on one table
# out of seven.
referenced_tables() {
  local file
  for file in "$@"; do
    grep -oE 'sbtest[0-9]+' "$file" || true
  done | sort -u
}

check_tables_present() { # engine tables...
  local engine=$1
  shift
  local found table missing=
  local in_list=
  for table in "$@"; do
    in_list="$in_list'$table',"
  done
  in_list=${in_list%,}
  found=$(bench_client_sql "$HOST" "$PORT" app "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND ENGINE = '$engine' AND TABLE_NAME IN ($in_list)" 2>/dev/null || true)
  if [ -z "$found" ]; then
    bench_die "cannot find $engine sbtest tables on $HOST (looked for: $*); restore the fixture/CDC snapshot first"
  fi
  for table in "$@"; do
    if ! printf '%s\n' "$found" | grep -Fxq "$table"; then
      missing="$missing $table"
    fi
  done
  if [ -n "$missing" ]; then
    bench_die "the selected queries need $engine tables missing from $HOST:$missing; restore the fixture/CDC snapshot first"
  fi
}

QUERY_FILES=$(select_query_files)
TABLE_LIST=$(referenced_tables $QUERY_FILES)
if [ -z "$TABLE_LIST" ]; then
  bench_die 'the selected query files reference no sbtest table'
fi

if [ "$TARGET" = proxysql ]; then
  bench_client_sql proxysql "$PORT" app "SELECT 1" >/dev/null \
    || bench_die 'cannot reach ProxySQL from the client container'
  bench_client_sql proxysql "$PORT" app "SELECT COUNT(*) FROM sbtest1" >/dev/null \
    || bench_die "ProxySQL cannot read $BENCH_DATABASE.sbtest1; check the active rules and the backend fixture"
  bench_client_sql proxysql "$PORT" app 'SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1' >/dev/null \
    || bench_die 'the routed report query cannot read sbtest1 on the replica; check rule 1 and the CDC snapshot'
else
  # shellcheck disable=SC2086
  check_tables_present "$ENGINE" $TABLE_LIST
  bench_log "$HOST: $ENGINE tables present:$TABLE_LIST"
fi

bench_meta_set label "$LABEL"
bench_meta_set scenario queries
bench_meta_set target "$TARGET"
bench_meta_set host "$HOST"
bench_meta_set port "$PORT"
bench_meta_set engine "${ENGINE:-proxysql}"
bench_meta_set tables_expected "$(printf '%s' "$TABLE_LIST" | tr ' ' ',')"
bench_meta_set repeat "$REPEATS"
bench_meta_set warmup "$WARMUP"
bench_meta_set concurrency "$CONCURRENCY"
bench_meta_set duration "$DURATION"
bench_meta_set bench_harness "bench/run_queries.sh"
bench_meta_set started_at "$(bench_iso_utc)"
if [ "$TARGET" = replica ]; then
  BENCH_FIXTURE_TABLES=$(bench_replica_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'DuckDB'" 2>/dev/null || true)
  BENCH_FIXTURE_ROWS=$(bench_replica_sql "SELECT COUNT(*) FROM \`$BENCH_DATABASE\`.sbtest1" 2>/dev/null || true)
  bench_meta_fixture_facts
elif [ "$TARGET" = source ]; then
  bench_measure_source_fixture
  bench_meta_fixture_facts
else
  bench_meta_fixture_facts
fi
bench_record_versions
bench_remote_deploy "$LABEL-$$"

if [ "$TARGET" = proxysql ]; then
  probe='SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1'
  bench_proxy_digest_reset
  bench_client_sql proxysql "$PORT" app "$probe" >/dev/null 2>&1 || true
  sleep 1
  route_rows=$(bench_proxy_route_matches_text "$probe" || true)
  if [ -z "$route_rows" ]; then
    bench_meta_set route_ok 0
    bench_meta_set route_detail 'no digest row for the report probe'
    bench_warn 'no ProxySQL digest row for the report probe; the active hostgroups are unknown'
  else
    route_hostgroups=$(printf '%s\n' "$route_rows" | cut -f1 | sort -u | tr '\n' ',' | sed 's/,$//')
    bench_meta_set route_detail "report probe -> hostgroup(s) $route_hostgroups"
    case $route_hostgroups in
      30) bench_meta_set route_ok 1 ;;
      *) bench_meta_set route_ok 0; bench_warn "the report probe reached hostgroup(s) $route_hostgroups; --target proxysql measures whatever the active rules route (not pure DuckDB)" ;;
    esac
  fi
  bench_proxy_digest_reset
fi

bench_event prepare_done "$TARGET"
bench_log "query run $LABEL -> $OUT_DIR"
args=(run_queries.py
  --host "$HOST" --port "$PORT" --user app --database "$BENCH_DATABASE"
  --target "$TARGET"
  --queries-dir "$BENCH_REMOTE_DIR/queries"
  --repeats "$REPEATS" --warmup "$WARMUP" --concurrency "$CONCURRENCY")
if [ "$DURATION" -gt 0 ]; then args+=(--duration "$DURATION"); fi
if [ -n "$QUERIES" ]; then args+=(--queries "$QUERIES"); fi

set +e
bench_remote_python "$BENCH_PASSWORD" "${args[@]}" \
  >"$OUT_DIR/queries-$TARGET.csv" 2>"$OUT_DIR/queries.log"
QUERY_RC=$?
set -e
case $QUERY_RC in
  0) ;;
  3) bench_partial "the query set reported errors on $TARGET (see queries.log)"; bench_meta_set query_errors 1 ;;
  *) bench_die "the query set failed on $TARGET, see $OUT_DIR/queries.log" ;;
esac
bench_event collect_done "$TARGET"

bench_meta_set finished_at "$(bench_iso_utc)"
bench_meta_set status "$BENCH_RUN_STATUS"
bench_meta_flush
if [ "$NO_SUMMARY" -eq 0 ]; then
  if ! python3 "$BENCH_DIR/summarize.py" "$OUT_DIR"; then
    bench_partial 'summarize.py failed for this run'
    bench_meta_set status "$BENCH_RUN_STATUS"
    bench_meta_flush || true
  fi
else
  bench_log "summary skipped (--no-summary)"
fi

if [ "$BENCH_RUN_STATUS" != ok ]; then FINAL_RC=3; fi
bench_log "done: $OUT_DIR (exit $FINAL_RC)"
exit "$FINAL_RC"
