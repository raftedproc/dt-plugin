#!/usr/bin/env bash
# Analytical query runner: one endpoint, bench/queries/*.sql, CSV + summary.
#
# Targets:
#   replica   DuckDB engine on the replica, direct connection
#   source    plain InnoDB MariaDB on the source, direct connection
#   proxysql  through ProxySQL on port 6033 (whatever the active rules route)
#
# The query runner inside the client container performs a warmup pass, then
# REPEATS measurement passes, and records every execution in queries-<target>.csv.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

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

usage() {
  cat <<'EOF'
Usage: run_queries.sh [options]

Run the analytical queries in bench/queries/*.sql against one endpoint.

Options:
  --target NAME       replica | source | proxysql (default: replica)
  --label NAME        artifact directory name (default: queries-<target>-<timestamp>)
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
  -h, --help          show this help

Output: <artifacts>/<label>/ with meta.json, queries-<target>.csv,
        events.jsonl, summary.md, summary.csv and summary.json.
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
    PORT=${PORT_OVERRIDE:-3306}
    ENGINE=DuckDB
    ERRLABEL=duckdb
    ;;
  source)
    HOST=${HOST_OVERRIDE:-source}
    PORT=${PORT_OVERRIDE:-3306}
    ENGINE=InnoDB
    ERRLABEL=innodb
    ;;
  proxysql)
    HOST=${HOST_OVERRIDE:-proxysql}
    PORT=${PORT_OVERRIDE:-6033}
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
EOF
}

if [ "$BENCH_DRY_RUN" -eq 1 ]; then
  print_plan
  exit 0
fi

bench_load_env
case $TARGET in
  replica) bench_require_stand replica client ;;
  source) bench_require_stand source client ;;
  proxysql) bench_require_stand proxysql client ;;
esac

if [ "$TARGET" = proxysql ]; then
  bench_client_sql proxysql 6033 app "SELECT 1" >/dev/null \
    || bench_die "cannot reach ProxySQL from the client container"
  bench_client_sql proxysql 6033 app "SELECT COUNT(*) FROM sbtest1" >/dev/null \
    || bench_die "ProxySQL cannot read $BENCH_DATABASE.sbtest1; check the active rules and the backend fixture"
  bench_client_sql proxysql 6033 app 'SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1' >/dev/null \
    || bench_die 'the routed report query cannot read sbtest1 on the replica; check rule 1 and the CDC snapshot'
else
  count=$(bench_client_sql "$HOST" "$PORT" app "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME LIKE 'sbtest%' AND ENGINE = '$ENGINE'" 2>/dev/null || true)
  case $count in ''|*[!0-9]*) bench_die "cannot inspect $ENGINE tables on $HOST" ;; esac
  if [ "$count" -lt 1 ]; then
    bench_die "no $ENGINE sbtest tables on $HOST; run the fixture/snapshot first"
  fi
  bench_log "$HOST: $count $ENGINE sbtest tables"
fi

if [ -z "$LABEL" ]; then LABEL="queries-$TARGET-$(date +%Y%m%d-%H%M%S)"; fi
OUT_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"
BENCH_RUN_DIR=$OUT_DIR
mkdir -p "$OUT_DIR"
: >"$OUT_DIR/meta.env"

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  bench_remote_cleanup || true
  if [ -d "$OUT_DIR" ]; then
    bench_meta_set finished_at "$(bench_iso_utc)"
    if [ "$rc" -eq 0 ]; then bench_meta_set status ok; else bench_meta_set status failed; fi
    bench_meta_flush || true
  fi
  exit "$rc"
}
trap cleanup EXIT INT TERM

bench_meta_set label "$LABEL"
bench_meta_set scenario queries
bench_meta_set target "$TARGET"
bench_meta_set host "$HOST"
bench_meta_set port "$PORT"
bench_meta_set repeat "$REPEATS"
bench_meta_set warmup "$WARMUP"
bench_meta_set concurrency "$CONCURRENCY"
bench_meta_set duration "$DURATION"
bench_meta_set started_at "$(bench_iso_utc)"
bench_meta_set git_commit "$(git -C "$BENCH_REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
bench_record_versions
bench_remote_deploy "$LABEL-$$"

bench_event prepare_done "$TARGET"
bench_log "query run $LABEL -> $OUT_DIR"
args=(run_queries.py
  --host "$HOST" --port "$PORT" --user app --database "$BENCH_DATABASE"
  --target "$TARGET"
  --queries-dir "$BENCH_REMOTE_DIR/queries"
  --repeats "$REPEATS" --warmup "$WARMUP" --concurrency "$CONCURRENCY")
if [ "$DURATION" -gt 0 ]; then args+=(--duration "$DURATION"); fi
if [ -n "$QUERIES" ]; then args+=(--queries "$QUERIES"); fi

if ! bench_remote_python "$BENCH_PASSWORD" "${args[@]}" \
     >"$OUT_DIR/queries-$TARGET.csv" 2>"$OUT_DIR/queries.log"; then
  bench_die "all queries failed on $TARGET, see $OUT_DIR/queries.log"
fi
bench_event collect_done "$TARGET"

bench_meta_set finished_at "$(bench_iso_utc)"
bench_meta_set status ok
bench_meta_flush
if [ "$NO_SUMMARY" -eq 0 ]; then
  python3 "$BENCH_DIR/summarize.py" "$OUT_DIR"
else
  bench_log "summary skipped (--no-summary)"
fi

bench_log "done: $OUT_DIR"
