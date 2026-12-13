#!/usr/bin/env bash
# ProxySQL scenarios A-E against the local docker stand.
#
#   A  sysbench -> MariaDB source directly (baseline)
#   B  sysbench -> ProxySQL -> source with every query rule disabled
#   C  sysbench -> ProxySQL with the report rule active; report queries run
#      concurrently and are verified to reach hostgroup 30 (the DuckDB replica)
#   D  the analytical query set -> DuckDB replica, directly and through
#      ProxySQL with a temporary catch-all report rule (hostgroup 30)
#   E  the same query set -> plain InnoDB MariaDB (source), directly
#
# All traffic stays inside the cdc-bench compose network; the controller uses
# docker exec only. ProxySQL rule changes are snapshotted and restored.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

SCENARIO_ARGS=()
SCENARIOS=()
LABEL=
RUNS=1
DURATION=60
WARMUP=10
RATE=0
THREADS=8
TABLES=8
TABLE_SIZE=100000
REPEATS=3
QUERY_WARMUP=1
QUERY_CONCURRENCY=1
SEED=
CONTEXT=
ENV_FILE=
ARTIFACTS=
C_QUERIES=01_group_by_bucket,03_order_by_k,06_group_by_k1000,07_top_n_by_sum
E_VIA_PROXY=0

REPORTS_PID=
PROXY_RULES_TOUCHED=0
PROXY_RULES_FILE=
PROXY_CATCHALL=0

usage() {
  cat <<'EOF'
Usage: run_proxysql.sh [options]

Run one or more ProxySQL scenarios. Every scenario writes its own artifact
directory with the raw sysbench output, query CSV, ProxySQL digest and a
summary produced by summarize.py.

Scenarios:
  --scenario NAME     a | b | c | d | e | all (repeatable, default: a)
  --runs N            repetitions (default: 1)
  --label NAME        artifact label (default: proxysql-<timestamp>); with
                      several scenarios each gets <label>/<scenario>

OLTP scenarios (a, b, c):
  --duration SEC      sysbench measurement window (default: 60)
  --warmup SEC        excluded sysbench warmup (default: 10)
  --rate N            sysbench rate, 0 = max (default: 0)
  --threads N         sysbench threads (default: 8)
  --tables N          sbtest tables (default: 8)
  --table-size N      rows per table (default: 100000)
  --seed N            sysbench rand seed (default: timestamp + run number)

Report scenarios (c, d, e):
  --repeats N         measurement passes over the query set (default: 3)
  --query-warmup N    warmup passes excluded from the report (default: 1)
  --query-concurrency N  parallel report workers (default: 1)
  --c-queries LIST    query stems routed in scenario C
                      (default: 01_group_by_bucket,03_order_by_k,06_group_by_k1000,07_top_n_by_sum)
  --e-via-proxy       also run the E query set through ProxySQL with rules
                      disabled (rules are restored afterwards)

Stand and output:
  --artifacts DIR     artifact root (default: local/artifacts/bench)
  --env-file FILE     stand credentials (default: local/.env)
  --context NAME      docker context (default: DOCKER_CONTEXT or local docker)
  --check             read-only prerequisite check, no load
  --dry-run           print the plan and exit without touching the stand
  -h, --help          show this help

Examples:
  bench/run_proxysql.sh --scenario a --duration 120 --runs 3
  bench/run_proxysql.sh --scenario b --scenario c --duration 120
  bench/run_proxysql.sh --scenario d --repeats 5
  bench/run_proxysql.sh --scenario e --e-via-proxy
  bench/run_proxysql.sh --scenario all --dry-run
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    --scenario) [ $# -ge 2 ] || bench_usage_error '--scenario needs a value'; SCENARIO_ARGS+=("$2"); shift ;;
    --runs) [ $# -ge 2 ] || bench_usage_error '--runs needs a value'; RUNS=$2; shift ;;
    --label) [ $# -ge 2 ] || bench_usage_error '--label needs a value'; LABEL=$2; shift ;;
    --duration) [ $# -ge 2 ] || bench_usage_error '--duration needs a value'; DURATION=$2; shift ;;
    --warmup) [ $# -ge 2 ] || bench_usage_error '--warmup needs a value'; WARMUP=$2; shift ;;
    --rate) [ $# -ge 2 ] || bench_usage_error '--rate needs a value'; RATE=$2; shift ;;
    --threads) [ $# -ge 2 ] || bench_usage_error '--threads needs a value'; THREADS=$2; shift ;;
    --tables) [ $# -ge 2 ] || bench_usage_error '--tables needs a value'; TABLES=$2; shift ;;
    --table-size) [ $# -ge 2 ] || bench_usage_error '--table-size needs a value'; TABLE_SIZE=$2; shift ;;
    --repeats) [ $# -ge 2 ] || bench_usage_error '--repeats needs a value'; REPEATS=$2; shift ;;
    --query-warmup) [ $# -ge 2 ] || bench_usage_error '--query-warmup needs a value'; QUERY_WARMUP=$2; shift ;;
    --query-concurrency) [ $# -ge 2 ] || bench_usage_error '--query-concurrency needs a value'; QUERY_CONCURRENCY=$2; shift ;;
    --c-queries) [ $# -ge 2 ] || bench_usage_error '--c-queries needs a value'; C_QUERIES=$2; shift ;;
    --seed) [ $# -ge 2 ] || bench_usage_error '--seed needs a value'; SEED=$2; shift ;;
    --e-via-proxy) E_VIA_PROXY=1 ;;
    --artifacts) [ $# -ge 2 ] || bench_usage_error '--artifacts needs a value'; ARTIFACTS=$2; shift ;;
    --env-file) [ $# -ge 2 ] || bench_usage_error '--env-file needs a value'; ENV_FILE=$2; shift ;;
    --context) [ $# -ge 2 ] || bench_usage_error '--context needs a value'; CONTEXT=$2; shift ;;
    --check) BENCH_CHECK_ONLY=1 ;;
    --dry-run) BENCH_DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) bench_usage_error "unknown argument: $1" ;;
  esac
  shift
done

bench_set_context "$CONTEXT"
if [ -n "$ENV_FILE" ]; then BENCH_ENV_FILE=$ENV_FILE; fi
if [ -n "$ARTIFACTS" ]; then BENCH_ARTIFACTS_ROOT=$ARTIFACTS; fi

bench_require_positive "$RUNS" --runs
bench_require_positive "$DURATION" --duration
bench_require_uint "$WARMUP" --warmup
bench_require_uint "$RATE" --rate
bench_require_positive "$THREADS" --threads
bench_require_positive "$TABLES" --tables
bench_require_positive "$TABLE_SIZE" --table-size
bench_require_positive "$REPEATS" --repeats
bench_require_uint "$QUERY_WARMUP" --query-warmup
bench_require_positive "$QUERY_CONCURRENCY" --query-concurrency
if [ -n "$SEED" ]; then bench_require_uint "$SEED" --seed; fi

add_scenario() {
  local candidate=$1 existing
  case $candidate in
    a|b|c|d|e) ;;
    *) bench_usage_error "unknown scenario: $candidate (expected a, b, c, d, e or all)" ;;
  esac
  for existing in ${SCENARIOS[@]+"${SCENARIOS[@]}"}; do
    if [ "$existing" = "$candidate" ]; then return 0; fi
  done
  SCENARIOS+=("$candidate")
}

if [ ${#SCENARIO_ARGS[@]} -eq 0 ]; then
  add_scenario a
else
  for item in "${SCENARIO_ARGS[@]}"; do
    case $item in
      all) add_scenario a; add_scenario b; add_scenario c; add_scenario d; add_scenario e ;;
      *) add_scenario "$item" ;;
    esac
  done
fi

if [ -z "$LABEL" ]; then LABEL="proxysql-$(date +%Y%m%d-%H%M%S)"; fi
BASE_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"

scenario_title() {
  case $1 in
    a) echo 'A: sysbench -> MariaDB напрямую (baseline)' ;;
    b) echo 'B: sysbench -> ProxySQL, все правила выключены' ;;
    c) echo 'C: sysbench -> ProxySQL, правило отчётов активно (hostgroup 30)' ;;
    d) echo 'D: аналитические запросы -> DuckDB, напрямую и через ProxySQL' ;;
    e) echo 'E: аналитические запросы -> обычная InnoDB MariaDB (source)' ;;
  esac
}

print_plan() {
  local scenario
  cat <<EOF
DRY-RUN: no container is touched.
scenarios:   $(printf '%s ' "${SCENARIOS[@]}")
runs:        $RUNS
label:       $LABEL
artifacts:   $BASE_DIR
env file:    $BENCH_ENV_FILE
containers:  source=$BENCH_SOURCE_CONTAINER replica=$BENCH_REPLICA_CONTAINER client=$BENCH_CLIENT_CONTAINER proxysql=$BENCH_PROXYSQL_CONTAINER
phases per run:
EOF
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) echo "  a: prepare -> warmup ${WARMUP}s -> measure ${DURATION}s, sysbench -> source:3306 -> collect" ;;
      b) echo '  b: prepare (snapshot and disable rules) -> warmup -> measure, sysbench -> proxysql:6033 -> restore rules' ;;
      c) echo "  c: prepare (rule 1 active, route verified) -> sysbench warmup -> concurrent reports + ${DURATION}s sysbench -> collect" ;;
      d) echo '  d: prepare -> DuckDB reports direct -> DuckDB reports via ProxySQL (temporary rule 90, hostgroup 30) -> collect' ;;
      e) echo '  e: prepare -> InnoDB reports direct (rules disabled via ProxySQL when --e-via-proxy) -> collect' ;;
    esac
  done
  cat <<EOF
output: $BASE_DIR/<scenario>/run-<n>/{sysbench-*.txt,queries-*.csv,proxysql-digest-*.tsv,summary.md,summary.csv}
EOF
}

if [ "$BENCH_DRY_RUN" -eq 1 ]; then
  print_plan
  exit 0
fi

bench_load_env

CHECKS_FAILED=0
check_pass() { printf 'PASS  %s\n' "$*"; }
check_fail() { printf 'FAIL  %s\n' "$*"; CHECKS_FAILED=$((CHECKS_FAILED + 1)); }

run_checks() {
  local container count plugin scenario need_source=0 need_replica=0 need_proxy=0
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) need_source=1 ;;
      b) need_source=1; need_proxy=1 ;;
      c) need_source=1; need_replica=1; need_proxy=1 ;;
      d) need_replica=1; need_proxy=1 ;;
      e) need_source=1 ;;
    esac
  done
  if [ "$E_VIA_PROXY" -eq 1 ]; then need_proxy=1; fi
  printf '== containers\n'
  if bench_container_running "$BENCH_CLIENT_CONTAINER"; then check_pass "$BENCH_CLIENT_CONTAINER is running"; else check_fail "$BENCH_CLIENT_CONTAINER is not running"; fi
  if [ "$need_source" -eq 1 ]; then
    if bench_container_running "$BENCH_SOURCE_CONTAINER"; then check_pass "$BENCH_SOURCE_CONTAINER is running"; else check_fail "$BENCH_SOURCE_CONTAINER is not running"; fi
  fi
  if [ "$need_replica" -eq 1 ]; then
    if bench_container_running "$BENCH_REPLICA_CONTAINER"; then check_pass "$BENCH_REPLICA_CONTAINER is running"; else check_fail "$BENCH_REPLICA_CONTAINER is not running"; fi
  fi
  if [ "$need_proxy" -eq 1 ]; then
    if bench_container_running "$BENCH_PROXYSQL_CONTAINER"; then check_pass "$BENCH_PROXYSQL_CONTAINER is running"; else check_fail "$BENCH_PROXYSQL_CONTAINER is not running"; fi
  fi
  printf '== fixtures\n'
  if [ "$need_source" -eq 1 ]; then
    count=$(bench_source_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME LIKE 'sbtest%' AND ENGINE = 'InnoDB'" 2>/dev/null || true)
    case $count in ''|*[!0-9]*) check_fail 'cannot inspect source fixture' ;; *) if [ "$count" -ge "$TABLES" ]; then check_pass "source: $count InnoDB tables"; else check_fail "source: $count InnoDB tables, need $TABLES"; fi ;; esac
  fi
  if [ "$need_replica" -eq 1 ]; then
    count=$(bench_replica_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME LIKE 'sbtest%' AND ENGINE = 'DuckDB'" 2>/dev/null || true)
    case $count in ''|*[!0-9]*) check_fail 'cannot inspect replica fixture' ;; *) if [ "$count" -ge "$TABLES" ]; then check_pass "replica: $count DuckDB tables"; else check_fail "replica: $count DuckDB tables, need $TABLES (CDC snapshot)"; fi ;; esac
  fi
  printf '== proxysql\n'
  if [ "$need_proxy" -eq 0 ]; then
    check_pass 'ProxySQL is not needed for the selected scenarios'
    printf '\n%s check(s) failed\n' "$CHECKS_FAILED"
    return "$CHECKS_FAILED"
  fi
  if bench_proxy_sql 'SELECT 1' >/dev/null 2>&1; then check_pass 'admin interface reachable'; else check_fail 'admin interface is not reachable'; fi
  count=$(bench_proxy_sql "SELECT COUNT(*) FROM runtime_mysql_servers WHERE status = 'ONLINE'" 2>/dev/null || true)
  case $count in
    2) check_pass 'both backends are ONLINE' ;;
    '') check_fail 'cannot read runtime_mysql_servers' ;;
    *) check_fail "$count backend(s) ONLINE, expected 2" ;;
  esac
  plugin=$(bench_proxy_rule_active 1 2>/dev/null || true)
  case $plugin in
    1) check_pass 'report rule 1 is active' ;;
    '') check_fail 'report rule 1 is missing' ;;
    *) check_fail "report rule 1 active=$plugin (scenario C expects 1)" ;;
  esac
  printf '\n%s check(s) failed\n' "$CHECKS_FAILED"
  return "$CHECKS_FAILED"
}

if [ "$BENCH_CHECK_ONLY" -eq 1 ]; then
  if run_checks; then exit 0; else exit 1; fi
fi

proxy_snapshot_rules() {
  PROXY_RULES_FILE="$RUN_DIR/proxy-rules-before.tsv"
  bench_proxy_rules_snapshot "$PROXY_RULES_FILE"
  PROXY_RULES_TOUCHED=1
}

proxy_restore_rules() {
  if [ "${PROXY_CATCHALL:-0}" -eq 1 ]; then
    bench_proxy_catchall_remove || bench_warn 'could not remove the temporary catch-all rule'
    PROXY_CATCHALL=0
  fi
  if [ "${PROXY_RULES_TOUCHED:-0}" -eq 1 ]; then
    if [ -r "${PROXY_RULES_FILE:-}" ]; then
      bench_proxy_rules_restore "$PROXY_RULES_FILE" || bench_warn 'could not restore ProxySQL query rules'
    fi
    PROXY_RULES_TOUCHED=0
  fi
}

proxy_require_rule() {
  local active
  active=$(bench_proxy_rule_active 1 2>/dev/null || true)
  if [ "$active" != 1 ]; then
    bench_die "ProxySQL rule 1 is not active (active='$active'); scenario C needs the report routing rule"
  fi
}

proxy_route_check() { # expected_hostgroup
  local expected=$1 row hostgroup
  bench_proxy_sql 'DELETE FROM stats_mysql_query_digest' >/dev/null
  bench_client_sql proxysql 6033 app 'SELECT id,k FROM sbtest1 ORDER BY k LIMIT 20' >/dev/null
  sleep 1
  row=$(bench_proxy_sql "SELECT hostgroup, count_star FROM stats_mysql_query_digest WHERE digest_text LIKE 'SELECT id%k FROM sbtest1 ORDER BY k%' ORDER BY count_star DESC LIMIT 1")
  if [ -z "$row" ]; then
    bench_meta_set route_ok 0
    bench_meta_set route_detail 'no digest row for the report query'
    bench_warn 'no query digest row found for the report probe'
    return 1
  fi
  hostgroup=${row%%$'\t'*}
  bench_meta_set route_detail "hostgroup=$hostgroup"
  if [ "$hostgroup" = "$expected" ]; then
    bench_meta_set route_ok 1
    return 0
  fi
  bench_meta_set route_ok 0
  bench_warn "report probe went to hostgroup $hostgroup, expected $expected"
  return 1
}

proxy_verify_report_digests() {
  local stem pattern row hostgroup failures=0 checked=0
  for stem in $(printf '%s' "$C_QUERIES" | tr ',' ' '); do
    case $stem in
      01_*) pattern='SELECT k % 100 AS bucket%COUNT(*)%' ;;
      03_*) pattern='SELECT id%k FROM sbtest1 ORDER BY k%' ;;
      06_*) pattern='SELECT k % 1000 AS b%' ;;
      07_*) pattern='SELECT k % 100 AS bucket%SUM(id)%' ;;
      *) continue ;;
    esac
    checked=$((checked + 1))
    row=$(bench_proxy_sql "SELECT hostgroup, count_star FROM stats_mysql_query_digest WHERE digest_text LIKE '$pattern' ORDER BY count_star DESC LIMIT 1" 2>/dev/null || true)
    if [ -z "$row" ]; then
      bench_warn "scenario C: no digest for $stem"
      failures=$((failures + 1))
      continue
    fi
    hostgroup=${row%%$'\t'*}
    if [ "$hostgroup" != 30 ]; then
      bench_warn "scenario C: $stem went to hostgroup $hostgroup"
      failures=$((failures + 1))
    fi
  done
  if [ "$checked" -eq 0 ]; then
    bench_meta_set route_ok 0
    bench_meta_set route_detail 'no digest patterns for the selected C queries'
    bench_warn 'scenario C: no known digest patterns for the selected queries; routing was not verified'
    return 1
  fi
  if [ "$failures" -eq 0 ]; then
    bench_meta_set route_ok 1
    bench_meta_set route_detail 'report digests -> hostgroup 30'
  else
    bench_meta_set route_ok 0
    bench_meta_set route_detail "$failures report digest(s) did not reach hostgroup 30"
  fi
  return "$failures"
}

run_sysbench_phase() { # host port user seed
  local host=$1 port=$2 user=$3 seed=$4
  bench_sysbench_target "$host" "$port" "$user"
  if [ "$WARMUP" -gt 0 ]; then
    bench_event warmup_start
    bench_sysbench_run "$RUN_DIR/sysbench-warmup.txt" "$WARMUP" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
    bench_event warmup_end
  fi
  bench_event measure_start
  bench_sysbench_run "$RUN_DIR/sysbench-measure.txt" "$DURATION" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event load_end
}

run_reports() { # target host port outfile queries repeats duration
  local target=$1 host=$2 port=$3 outfile=$4 queries=$5 repeats=$6 duration=$7
  local args
  args=(run_queries.py --host "$host" --port "$port" --user app --database "$BENCH_DATABASE"
    --target "$target" --queries-dir "$BENCH_REMOTE_DIR/queries"
    --repeats "$repeats" --warmup "$QUERY_WARMUP" --concurrency "$QUERY_CONCURRENCY")
  if [ -n "$queries" ]; then args+=(--queries "$queries"); fi
  if [ "$duration" -gt 0 ]; then args+=(--duration "$duration"); fi
  if ! bench_remote_python "$BENCH_PASSWORD" "${args[@]}" >"$outfile" 2>"$outfile.log"; then
    bench_warn "query target $target reported errors, see $outfile.log"
    return 1
  fi
}

scenario_a() {
  bench_require_no_sysbench
  bench_event prepare_done 'source-direct'
  run_sysbench_phase source 3306 bench "$SEED_VALUE"
}

scenario_b() {
  bench_require_no_sysbench
  bench_require_stand proxysql
  proxy_snapshot_rules
  bench_proxy_rules_disable
  bench_log 'ProxySQL query rules disabled for scenario B'
  bench_event prepare_done 'proxy-no-rules'
  run_sysbench_phase proxysql 6033 app "$SEED_VALUE"
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-b.tsv"
  proxy_restore_rules
}

scenario_c() {
  local seed=$1 args
  bench_require_no_sysbench
  bench_require_stand proxysql
  proxy_require_rule
  bench_event prepare_done 'proxy-rule-30'
  proxy_route_check 30 || bench_die 'scenario C: the report query was not routed to hostgroup 30'
  bench_sysbench_target proxysql 6033 app
  if [ "$WARMUP" -gt 0 ]; then
    bench_event warmup_start
    bench_sysbench_run "$RUN_DIR/sysbench-warmup.txt" "$WARMUP" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
    bench_event warmup_end
  fi
  args=(run_queries.py --host proxysql --port 6033 --user app --database "$BENCH_DATABASE"
    --target proxy-reports --queries-dir "$BENCH_REMOTE_DIR/queries"
    --queries "$C_QUERIES" --repeats 1000 --warmup 0
    --concurrency "$QUERY_CONCURRENCY" --duration "$DURATION")
  bench_remote_python "$BENCH_PASSWORD" "${args[@]}" \
    >"$RUN_DIR/queries-proxy-reports.csv" 2>"$RUN_DIR/queries-proxy-reports.log" &
  REPORTS_PID=$!
  bench_event measure_start
  bench_sysbench_run "$RUN_DIR/sysbench-measure.txt" "$DURATION" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event load_end
  if ! wait "$REPORTS_PID"; then
    bench_warn 'scenario C: the concurrent report stream reported errors'
  fi
  REPORTS_PID=
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-c.tsv"
  proxy_verify_report_digests || bench_warn 'scenario C: some report digests did not reach hostgroup 30'
}

scenario_d() {
  bench_require_stand proxysql
  bench_event prepare_done 'replica-direct'
  run_reports replica-direct replica 3306 "$RUN_DIR/queries-replica-direct.csv" "" "$REPEATS" 0 \
    || bench_die 'scenario D: the direct DuckDB query set failed'
  bench_proxy_sql 'DELETE FROM stats_mysql_query_digest' >/dev/null
  PROXY_CATCHALL=1
  bench_proxy_catchall_add 30
  bench_event measure_start 'proxy-routed'
  run_reports proxy-routed proxysql 6033 "$RUN_DIR/queries-proxy-routed.csv" "" "$REPEATS" 0 \
    || bench_warn 'scenario D: the proxied DuckDB query set reported errors'
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-d.tsv"
  local bad
  bad=$(bench_proxy_sql "SELECT COUNT(*) FROM stats_mysql_query_digest WHERE hostgroup <> 30 AND digest_text LIKE 'SELECT%'" 2>/dev/null || true)
  case $bad in
    0|'') bench_meta_set route_ok 1; bench_meta_set route_detail 'all SELECT digests -> hostgroup 30' ;;
    *) bench_meta_set route_ok 0; bench_meta_set route_detail "$bad SELECT digest(s) outside hostgroup 30"; bench_warn "$bad SELECT digest(s) outside hostgroup 30 in scenario D" ;;
  esac
  bench_proxy_catchall_remove
  PROXY_CATCHALL=0
}

scenario_e() {
  bench_event prepare_done 'source-direct'
  run_reports source-direct source 3306 "$RUN_DIR/queries-source-direct.csv" "" "$REPEATS" 0 \
    || bench_die 'scenario E: the direct InnoDB query set failed'
  if [ "$E_VIA_PROXY" -eq 1 ]; then
    bench_require_stand proxysql
    proxy_snapshot_rules
    bench_proxy_rules_disable
    bench_log 'ProxySQL query rules disabled for the E proxy comparison'
    run_reports proxy-via-source proxysql 6033 "$RUN_DIR/queries-proxy-via-source.csv" "" "$REPEATS" 0 \
      || bench_warn 'scenario E: the proxied InnoDB query set reported errors'
    bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-e.tsv"
    proxy_restore_rules
  fi
}

run_one() { # scenario run_index label_dir
  local scenario=$1 run_index=$2 label_dir=$3
  RUN_INDEX=$run_index
  RUN_DIR="$label_dir/run-$run_index"
  BENCH_RUN_DIR=$RUN_DIR
  REPORTS_PID=
  mkdir -p "$RUN_DIR"
  : >"$RUN_DIR/meta.env"
  SEED_VALUE=${SEED:-$(( $(date +%s) + run_index ))}
  bench_meta_set label "$BASE_LABEL"
  bench_meta_set scenario "$scenario"
  bench_meta_set scenario_title "$(scenario_title "$scenario")"
  bench_meta_set run "$run_index"
  bench_meta_set started_at "$(bench_iso_utc)"
  bench_meta_set git_commit "$(git -C "$BENCH_REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  bench_meta_set rate "$RATE"
  bench_meta_set duration "$DURATION"
  bench_meta_set warmup "$WARMUP"
  bench_meta_set threads "$THREADS"
  bench_meta_set tables "$TABLES"
  bench_meta_set table_size "$TABLE_SIZE"
  bench_meta_set repeats "$REPEATS"
  bench_meta_set query_warmup "$QUERY_WARMUP"
  bench_meta_set query_concurrency "$QUERY_CONCURRENCY"
  bench_meta_set c_queries "$C_QUERIES"
  bench_meta_set e_via_proxy "$E_VIA_PROXY"
  bench_meta_set seed "$SEED_VALUE"
  bench_record_versions
  bench_remote_deploy "$BASE_LABEL-$scenario-$run_index-$$"
  bench_log "run $scenario/$run_index -> $RUN_DIR"
  bench_event prepare_start
  case $scenario in
    a) scenario_a ;;
    b) scenario_b ;;
    c) scenario_c "$SEED_VALUE" ;;
    d) scenario_d ;;
    e) scenario_e ;;
  esac
  bench_event collect_start
  bench_event collect_done
  bench_meta_set finished_at "$(bench_iso_utc)"
  bench_meta_set status ok
  bench_meta_flush
  python3 "$BENCH_DIR/summarize.py" "$RUN_DIR" --quiet || bench_warn 'summarize.py failed for this run'
  BENCH_RUN_DIR=
  bench_remote_cleanup
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  bench_cleanup_sysbench || true
  if [ -n "${REPORTS_PID:-}" ] && kill -0 "$REPORTS_PID" 2>/dev/null; then
    kill "$REPORTS_PID" 2>/dev/null || true
    wait "$REPORTS_PID" 2>/dev/null || true
  fi
  "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" pkill -f '/remote/run_queries.py' >/dev/null 2>&1 || true
  proxy_restore_rules || true
  if [ -n "${BENCH_RUN_DIR:-}" ] && [ -d "$BENCH_RUN_DIR" ]; then
    bench_meta_set finished_at "$(bench_iso_utc)"
    if [ "$rc" -eq 0 ]; then bench_meta_set status ok; else bench_meta_set status failed; fi
    bench_meta_flush || true
  fi
  bench_remote_cleanup || true
  exit "$rc"
}

preflight() {
  local scenario
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) bench_require_stand source client ;;
      b|c) bench_require_stand source replica client proxysql ;;
      d) bench_require_stand replica client proxysql ;;
      e) bench_require_stand source client ;;
    esac
  done
  if [ "$E_VIA_PROXY" -eq 1 ]; then bench_require_stand proxysql; fi
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a|b|c|e) bench_require_source_fixture "$TABLES" ;;
    esac
    case $scenario in
      c|d) bench_require_replica_fixture "$TABLES" ;;
    esac
    case $scenario in
      a|b|c) bench_require_no_sysbench ;;
    esac
  done
}

BASE_LABEL="$LABEL"
mkdir -p "$BASE_DIR"
preflight
trap cleanup EXIT INT TERM

for scenario in "${SCENARIOS[@]}"; do
  if [ ${#SCENARIOS[@]} -eq 1 ]; then
    LABEL_DIR=$BASE_DIR
  else
    LABEL_DIR="$BASE_DIR/$scenario"
  fi
  mkdir -p "$LABEL_DIR"
  for RUN_INDEX in $(seq 1 "$RUNS"); do
    run_one "$scenario" "$RUN_INDEX" "$LABEL_DIR"
  done
  python3 "$BENCH_DIR/summarize.py" "$LABEL_DIR" --quiet || bench_warn 'summarize.py failed for this label'
done

if [ ${#SCENARIOS[@]} -gt 1 ]; then
  {
    printf '# %s: сводки по сценариям\n\n' "$BASE_LABEL"
    printf 'Каждый сценарий лежит в своём подкаталоге.\n\n'
    for scenario in "${SCENARIOS[@]}"; do
      printf '* [%s](%s/summary.md)\n' "$scenario" "$scenario"
    done
  } >"$BASE_DIR/summary.md"
fi

bench_log "done: $BASE_DIR"
