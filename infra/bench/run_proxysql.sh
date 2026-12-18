#!/usr/bin/env bash
# ProxySQL scenarios A-F against the local docker stand.
#
#   A  sysbench -> MariaDB source directly (baseline)
#   B  sysbench -> ProxySQL -> source with every query rule disabled
#   C  sysbench -> ProxySQL with the report rule active; report queries run
#      concurrently and are verified to reach hostgroup 30 (the DuckDB replica)
#   D  the analytical query set -> DuckDB replica, directly and through
#      ProxySQL with a temporary catch-all report rule (hostgroup 30)
#   E  the same query set -> plain InnoDB MariaDB (source), directly
#   F  scenario C with every query rule disabled: sysbench -> ProxySQL ->
#      source while the same report queries run concurrently and are verified
#      to reach hostgroup 10 (the InnoDB source). Paired with C it shows what
#      the reports cost the OLTP stream, and how long they take, on InnoDB.
#
# All traffic stays inside the cdc-bench compose network; the controller uses
# docker exec only. ProxySQL rule changes are snapshotted and restored.
#
# Exit codes: 0 ok, 1 failed, 2 usage error, 3 partial run, 75 another run
# holds the stand lock.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

BENCH_ORIGINAL_ARGS=("$@")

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
REPEATS=20
QUERY_WARMUP=1
QUERY_CONCURRENCY=1
SEED=
CONTEXT=
ENV_FILE=
ARTIFACTS=
C_QUERIES=01_group_by_bucket,03_order_by_k,06_group_by_k1000,07_top_n_by_sum
E_VIA_PROXY=0
FINAL_RC=0

REPORTS_PID=
PROXY_RULES_TOUCHED=0
PROXY_RULES_FILE=
PROXY_CATCHALL=0
# Set by cleanup_leftover_catchall in the preflight: 1 when a killed scenario D
# had left rule 90 active and this run removed it.
BENCH_RULE90_LEFTOVER=

usage() {
  cat <<'EOF'
Usage: run_proxysql.sh [options]

Run one or more ProxySQL scenarios. Every scenario writes its own artifact
directory with the raw sysbench output, query CSV, ProxySQL digest and a
summary produced by summarize.py.

Scenarios:
  --scenario NAME     a | b | c | d | e | f | all (repeatable, default: a);
                      all = a b c d e, f runs only when it is named
  --runs N            repetitions (default: 1); every second repetition runs
                      the scenarios in reverse order
  --label NAME        artifact label, letters/digits/._- only
                      (default: proxysql-<timestamp>); with several scenarios
                      each gets <label>/<scenario>. An existing non-empty label
                      directory is refused unless --force-label is given.
  --force-label       replace an existing artifact directory with this label

OLTP scenarios (a, b, c, f):
  --duration SEC      sysbench measurement window (default: 60)
  --warmup SEC        excluded sysbench warmup (default: 10)
  --rate N            sysbench rate, 0 = max (default: 0)
  --threads N         sysbench threads (default: 8)
  --tables N          sbtest tables (default: 8)
  --table-size N      rows per table requested from sysbench (default: 100000)
  --seed N            sysbench rand seed (default: timestamp + run number)

Report scenarios (c, d, e, f):
  --repeats N         measurement passes over the query set (default: 20; p95 is
                      reported only from 20 samples)
  --query-warmup N    untimed warm-up executions per query and connection (default: 1)
  --query-concurrency N  parallel report workers (default: 1; the direct/proxy and
                      other paired comparisons always run with 1)
  --c-queries LIST    query stems of the concurrent report stream in scenarios C and F
                      (default: 01_group_by_bucket,03_order_by_k,06_group_by_k1000,07_top_n_by_sum)
  --e-via-proxy       also run the E query set through ProxySQL with rules
                      disabled (rules are restored afterwards)

Stand and output:
  --artifacts DIR     artifact root (default: local/artifacts/bench)
  --env-file FILE     stand credentials (default: local/.env)
  --context NAME      docker context (default: DOCKER_CONTEXT or local docker)
  --check             read-only prerequisite check, no load
  --dry-run           print the plan and exit without touching the stand
  --force             take over a lock whose owner cannot be verified on this
                      host (a live run is never overridden)
  -h, --help          show this help

Exit codes:
  0   every run finished with status "ok"
  1   a run failed (status "failed", see run.log and meta.json)
  2   usage error
  3   a run is usable but partial (status "partial": report query errors, a
      failed routing verification for some report digest, summarize.py failure)
  75  another harness process holds the stand lock

Examples:
  bench/run_proxysql.sh --scenario a --duration 120 --runs 3
  bench/run_proxysql.sh --scenario b --scenario c --duration 120
  bench/run_proxysql.sh --scenario d --repeats 5
  bench/run_proxysql.sh --scenario e --e-via-proxy
  bench/run_proxysql.sh --scenario c --scenario f --rate 2000 --duration 180 --runs 3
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
    --force) BENCH_FORCE_LOCK=1 ;;
    --force-label) BENCH_FORCE_LABEL=1 ;;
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
    a|b|c|d|e|f) ;;
    *) bench_usage_error "unknown scenario: $candidate (expected a, b, c, d, e, f or all)" ;;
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
bench_validate_label "$LABEL"
BASE_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"
BASE_LABEL="$LABEL"

scenario_title() {
  case $1 in
    a) echo 'A: sysbench -> MariaDB напрямую (baseline)' ;;
    b) echo 'B: sysbench -> ProxySQL, все правила выключены' ;;
    c) echo 'C: sysbench -> ProxySQL, правило отчётов активно (hostgroup 30)' ;;
    d) echo 'D: аналитические запросы -> DuckDB, напрямую и через ProxySQL' ;;
    e) echo 'E: аналитические запросы -> обычная InnoDB MariaDB (source)' ;;
    f) echo 'F: sysbench -> ProxySQL, правила выключены, отчёты идут в InnoDB source (hostgroup 10)' ;;
  esac
}

scenario_order() {
  local index
  if [ $(( $1 % 2 )) -eq 1 ]; then
    printf '%s\n' "${SCENARIOS[@]}"
  else
    for (( index = ${#SCENARIOS[@]} - 1; index >= 0; index-- )); do
      printf '%s\n' "${SCENARIOS[$index]}"
    done
  fi
}

print_plan() {
  local scenario
  cat <<EOF
DRY-RUN: no container is touched.
scenarios:   $(printf '%s ' "${SCENARIOS[@]}")
runs:        $RUNS
order:       odd repeats: $(scenario_order 1 | tr '\n' ' '); even repeats: $(scenario_order 2 | tr '\n' ' ')
label:       $LABEL
artifacts:   $BASE_DIR
env file:    $BENCH_ENV_FILE
containers:  source=$BENCH_SOURCE_CONTAINER replica=$BENCH_REPLICA_CONTAINER client=$BENCH_CLIENT_CONTAINER proxysql=$BENCH_PROXYSQL_CONTAINER
phases per run:
EOF
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) echo "  a: prepare -> warmup ${WARMUP}s -> measure ${DURATION}s, sysbench -> source:${BENCH_SOURCE_PORT} -> collect" ;;
      b) echo '  b: prepare (snapshot and disable rules) -> warmup -> measure, sysbench -> proxysql -> restore rules' ;;
      c) echo "  c: prepare (rule 1 active, route verified) -> sysbench warmup -> concurrent reports + ${DURATION}s sysbench -> collect" ;;
      d) echo "  d: prepare -> DuckDB reports direct and via ProxySQL (temporary rule 90, hostgroup 30), interleaved ABBA, ${REPEATS} rounds, concurrency 1 -> collect" ;;
      e) echo "  e: prepare -> InnoDB reports direct (interleaved ABBA with ProxySQL, rules disabled, when --e-via-proxy), ${REPEATS} rounds -> collect" ;;
      f) echo "  f: prepare (snapshot and disable rules, route verified to hostgroup 10) -> sysbench warmup -> concurrent reports + ${DURATION}s sysbench -> restore rules -> collect" ;;
    esac
  done
  if [ ${#SCENARIOS[@]} -eq 1 ]; then
    echo "output:      $BASE_DIR/run-<n>/{sysbench-*.txt,queries-*.csv,proxysql-digest-*.tsv,summary.md,summary.csv}"
  else
    echo "output:      $BASE_DIR/<scenario>/run-<n>/{sysbench-*.txt,queries-*.csv,proxysql-digest-*.tsv,summary.md,summary.csv}"
  fi
  echo 'routing:     verified against stats_mysql_query_digest with normalized digest text (literals -> ?)'
  echo 'lock:        one harness run per stand; a second invocation exits 75'
}

if [ "$BENCH_DRY_RUN" -eq 1 ]; then
  print_plan
  exit 0
fi

bench_load_env db proxy

CHECKS_FAILED=0
check_pass() { printf 'PASS  %s\n' "$*"; }
check_fail() { printf 'FAIL  %s\n' "$*"; CHECKS_FAILED=$((CHECKS_FAILED + 1)); }
check_note() { printf 'NOTE  %s\n' "$*"; }

check_backend_online() { # hostgroup label
  local hostgroup=$1 label=$2 count
  count=$(bench_proxy_sql "SELECT COUNT(*) FROM runtime_mysql_servers WHERE hostgroup_id=$hostgroup AND status='ONLINE'" 2>/dev/null || true)
  case $count in
    ''|*[!0-9]*) check_fail "cannot read hostgroup $hostgroup of runtime_mysql_servers" ;;
    *) if [ "$count" -ge 1 ]; then check_pass "hostgroup $hostgroup ($label) has $count ONLINE backend(s)"; else check_fail "hostgroup $hostgroup ($label) has no ONLINE backend"; fi ;;
  esac
}

run_checks() {
  local container count plugin scenario state rows need_source=0 need_replica=0 need_proxy=0
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) need_source=1 ;;
      b) need_source=1; need_proxy=1 ;;
      c) need_source=1; need_replica=1; need_proxy=1 ;;
      d) need_replica=1; need_proxy=1 ;;
      e) need_source=1 ;;
      f) need_source=1; need_proxy=1 ;;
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
    count=$(bench_source_fixture_tables)
    case $count in ''|*[!0-9]*) check_fail 'cannot inspect source fixture' ;; *) if [ "$count" -ge "$TABLES" ]; then check_pass "source: $count InnoDB tables"; else check_fail "source: $count InnoDB tables, need $TABLES"; fi ;; esac
    # --table-size drives the id range sysbench writes to; a fixture that is
    # smaller than the request makes updates and point selects touch nothing.
    rows=$(bench_source_sql "SELECT COUNT(*) FROM \`$BENCH_DATABASE\`.sbtest1" 2>/dev/null || true)
    case $(bench_fixture_size_verdict "$rows" "$TABLE_SIZE") in
      ok) check_pass "source: sbtest1 has $rows rows, matches --table-size $TABLE_SIZE" ;;
      short) check_fail "source: sbtest1 has $rows rows but --table-size $TABLE_SIZE: sysbench would update ids that do not exist; pass --table-size $rows or rebuild the fixture" ;;
      long) check_note "source: sbtest1 has $rows rows, more than --table-size $TABLE_SIZE: the load touches ids 1..$TABLE_SIZE only" ;;
      *) check_fail 'cannot count the rows of source sbtest1' ;;
    esac
  fi
  if [ "$need_replica" -eq 1 ]; then
    count=$(bench_replica_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'DuckDB'" 2>/dev/null || true)
    case $count in ''|*[!0-9]*) check_fail 'cannot inspect replica fixture' ;; *) if [ "$count" -ge "$TABLES" ]; then check_pass "replica: $count DuckDB tables"; else check_fail "replica: $count DuckDB tables, need $TABLES (CDC snapshot)"; fi ;; esac
  fi
  printf '== proxysql\n'
  if [ "$need_proxy" -eq 0 ]; then
    check_pass 'ProxySQL is not needed for the selected scenarios'
    printf '\n%s check(s) failed\n' "$CHECKS_FAILED"
    return "$CHECKS_FAILED"
  fi
  if bench_proxy_sql 'SELECT 1' >/dev/null 2>&1; then check_pass 'admin interface reachable'; else check_fail 'admin interface is not reachable'; fi
  # The checks follow the preflight exactly: B only needs the source
  # hostgroup, D only the replica hostgroup, C needs both.
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      b|f) check_backend_online 10 'source' ;;
      c) check_backend_online 10 'source'; check_backend_online 30 'replica' ;;
      d) check_backend_online 30 'replica' ;;
      e) if [ "$E_VIA_PROXY" -eq 1 ]; then check_backend_online 10 'source'; fi ;;
    esac
  done
  for scenario in "${SCENARIOS[@]}"; do
    if [ "$scenario" = c ]; then
      plugin=$(bench_proxy_rule_active 1 2>/dev/null || true)
      case $plugin in
        1) check_pass 'report rule 1 is active' ;;
        '') check_fail 'report rule 1 is missing' ;;
        *) check_fail "report rule 1 active=$plugin (scenario C expects 1)" ;;
      esac
    fi
  done
  # rule_id=90 is the harness' temporary catch-all (scenario D). A killed D
  # leaves it active, and then scenario C sends the whole OLTP stream to the
  # DuckDB replica while the report-only routing check still passes.
  state=$(bench_proxy_rule90_state)
  case $state in
    active) check_fail 'rule 90 (^SELECT -> hostgroup 30) is active: a previous scenario D left its catch-all rule behind, and scenario C would measure a hybrid route. The next run removes it in the preflight; to fix now: DELETE FROM mysql_query_rules WHERE rule_id=90; LOAD MYSQL QUERY RULES TO RUNTIME' ;;
    inactive) check_pass 'reserved rule 90 exists but is inactive' ;;
    absent) check_pass 'no leftover catch-all rule 90' ;;
    *) check_fail 'cannot read rule 90 from runtime_mysql_query_rules' ;;
  esac
  printf '\n%s check(s) failed\n' "$CHECKS_FAILED"
  return "$CHECKS_FAILED"
}

if [ "$BENCH_CHECK_ONLY" -eq 1 ]; then
  if run_checks; then exit 0; else exit 1; fi
fi

proxy_snapshot_rules() {
  local persist=
  PROXY_RULES_FILE="$RUN_DIR/proxy-rules-before.tsv"
  bench_proxy_rules_snapshot "$PROXY_RULES_FILE"
  PROXY_RULES_TOUCHED=1
  # The same snapshot is kept outside the label directory, because
  # --force-label removes <label> (and with it the only record of the rules
  # the stand had before the harness changed them).
  persist=$(bench_proxy_rules_snapshot_persist "$PROXY_RULES_FILE" || true)
  if [ -n "$persist" ]; then
    bench_meta_set proxy_rules_snapshot "$persist"
    bench_log "ProxySQL rule snapshot kept in $persist"
  fi
}

proxy_restore_rules() {
  local touched=0 ok=0
  if [ "${PROXY_CATCHALL:-0}" -eq 1 ]; then
    touched=1
    if bench_proxy_catchall_remove; then
      PROXY_CATCHALL=0
    else
      ok=1
      bench_warn 'could not remove the temporary catch-all rule 90'
    fi
  fi
  if [ "${PROXY_RULES_TOUCHED:-0}" -eq 1 ]; then
    touched=1
    if [ -r "${PROXY_RULES_FILE:-}" ]; then
      bench_proxy_rules_restore "$PROXY_RULES_FILE" || { ok=1; bench_warn 'could not restore ProxySQL query rules'; }
    else
      ok=1
      bench_warn "the ProxySQL rule snapshot ${PROXY_RULES_FILE:-<unset>} is not readable; the rules were not restored"
    fi
    PROXY_RULES_TOUCHED=0
  fi
  if [ "$touched" -eq 0 ]; then return 0; fi
  if [ "$ok" -eq 0 ]; then
    bench_meta_set proxy_rules_restored 1
    return 0
  fi
  bench_meta_set proxy_rules_restored 0
  return 1
}

# A SIGKILL during scenario D leaves the temporary catch-all rule 90 active.
# Every scenario then inherits it: B disables and 'restores' it, and in C all
# SELECTs that rule 1 does not match (the whole sysbench OLTP stream) go to
# hostgroup 30, i.e. to the DuckDB replica, while the report-only routing check
# still reports route_ok=1. Remove it before any scenario runs, and say so.
cleanup_leftover_catchall() {
  local state
  state=$(bench_proxy_rule90_state)
  case $state in
    active)
      bench_warn 'rule 90 (^SELECT -> hostgroup 30) is active: a previous scenario D was killed before it removed its temporary catch-all rule'
      if bench_proxy_catchall_remove; then
        BENCH_RULE90_LEFTOVER=1
        bench_log 'removed the leftover catch-all rule 90; scenarios measure the configured routing again'
      else
        bench_die 'cannot remove the leftover catch-all rule 90; scenario C would route every SELECT to hostgroup 30 and measure the wrong thing'
      fi
      ;;
    inactive)
      BENCH_RULE90_LEFTOVER=0
      bench_log 'reserved rule 90 exists but is inactive; nothing to clean up'
      ;;
    absent)
      BENCH_RULE90_LEFTOVER=0
      ;;
    *)
      BENCH_RULE90_LEFTOVER=unknown
      bench_warn 'cannot read rule 90 from runtime_mysql_query_rules; check the ProxySQL routing before trusting scenario C'
      ;;
  esac
}

proxy_require_rule() {
  local active
  active=$(bench_proxy_rule_active 1 2>/dev/null || true)
  if [ "$active" != 1 ]; then
    bench_die "ProxySQL rule 1 is not active (active='$active'); scenario C needs the report routing rule"
  fi
}

# Verify the routing of one probe through ProxySQL. The digest_text is
# normalized by ProxySQL (literals -> ?, whitespace collapsed), so the probe is
# compared in canonical form instead of with a hand-written LIKE pattern built
# from raw SQL text. The probe statement itself is written without a space
# after the comma, because rule 1 matches the raw statement text.
proxy_route_check() { # expected_hostgroup
  local expected=$1 probe rows hostgroups
  probe='SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1'
  bench_proxy_digest_reset
  bench_client_sql proxysql "$BENCH_PROXY_PORT" app "$probe" >/dev/null 2>&1 || true
  sleep 1
  rows=$(bench_proxy_route_matches_text "$probe" || true)
  if [ -z "$rows" ]; then
    bench_meta_set route_ok 0
    bench_meta_set route_detail 'no digest row for the report probe'
    bench_warn 'no ProxySQL digest row found for the report probe; check that query digest collection is enabled'
    return 1
  fi
  hostgroups=$(printf '%s\n' "$rows" | cut -f1 | sort -u | tr '\n' ',' | sed 's/,$//')
  bench_meta_set route_detail "probe hostgroups=$hostgroups (expected $expected)"
  if [ "$hostgroups" = "$expected" ]; then
    bench_meta_set route_ok 1
    bench_proxy_digest_reset
    return 0
  fi
  bench_meta_set route_ok 0
  bench_warn "report probe reached hostgroup(s) $hostgroups, expected $expected"
  return 1
}

# Verify that every report query of scenario C reached hostgroup 30 (scenario
# F: hostgroup 10). The comparison uses the canonical form of the query file
# (whitespace removed, literals replaced by ?), which is exactly what ProxySQL
# stores as digest_text, so it works for 01/03/06/07 alike.
proxy_verify_report_digests() {
  local name=$1 expected=$2 stem file rows failures=0 checked=0 hostgroups
  for stem in $(printf '%s' "$C_QUERIES" | tr ',' ' '); do
    file="$BENCH_DIR/queries/$stem.sql"
    if [ ! -r "$file" ]; then
      bench_warn "scenario $name: no query file for '$stem' under bench/queries"
      failures=$((failures + 1))
      continue
    fi
    checked=$((checked + 1))
    rows=$(bench_proxy_route_matches_file "$file" || true)
    if [ -z "$rows" ]; then
      bench_warn "scenario $name: no digest row for $stem"
      failures=$((failures + 1))
      continue
    fi
    hostgroups=$(printf '%s\n' "$rows" | cut -f1 | sort -u | tr '\n' ',' | sed 's/,$//')
    if [ "$hostgroups" != "$expected" ]; then
      bench_warn "scenario $name: $stem reached hostgroup(s) $hostgroups instead of $expected"
      failures=$((failures + 1))
    fi
  done
  if [ "$checked" -eq 0 ]; then
    bench_meta_set route_ok 0
    bench_meta_set route_detail 'no report queries were checked'
    bench_warn "scenario $name: no report query files to verify; routing was not checked"
    return 1
  fi
  if [ "$failures" -eq 0 ]; then
    bench_meta_set route_ok 1
    bench_meta_set route_detail "all $checked report queries -> hostgroup $expected"
  else
    bench_meta_set route_ok 0
    bench_meta_set route_detail "$failures of $checked report queries did not reach hostgroup $expected"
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

# Returns the raw exit code of run_queries.py: 0 ok, 3 partial, 1 all failed.
run_reports() { # target host port outfile queries repeats duration
  local target=$1 host=$2 port=$3 outfile=$4 queries=$5 repeats=$6 duration=$7
  local args
  args=(run_queries.py --host "$host" --port "$port" --user app --database "$BENCH_DATABASE"
    --target "$target" --queries-dir "$BENCH_REMOTE_DIR/queries"
    --repeats "$repeats" --warmup "$QUERY_WARMUP" --concurrency "$QUERY_CONCURRENCY")
  if [ -n "$queries" ]; then args+=(--queries "$queries"); fi
  if [ "$duration" -gt 0 ]; then args+=(--duration "$duration"); fi
  bench_remote_python "$BENCH_PASSWORD" "${args[@]}" >"$outfile" 2>"$outfile.log"
}

run_reports_paired() { # first_target first_host first_port second_target second_host second_port outfile
  local first=$1 first_host=$2 first_port=$3 second=$4 second_host=$5 second_port=$6 outfile=$7
  local args
  if [ "$QUERY_CONCURRENCY" -ne 1 ]; then
    bench_warn "paired comparison $first vs $second runs with concurrency 1, --query-concurrency $QUERY_CONCURRENCY is ignored"
  fi
  args=(run_queries.py --host "$first_host" --port "$first_port" --user app --database "$BENCH_DATABASE"
    --target "$first" --also "$second=$second_host:$second_port"
    --queries-dir "$BENCH_REMOTE_DIR/queries"
    --repeats "$REPEATS" --warmup "$QUERY_WARMUP" --concurrency 1
    --seed "$SEED_VALUE" --ratio "$second/$first")
  bench_remote_python "$BENCH_PASSWORD" "${args[@]}" >"$outfile" 2>"$outfile.log"
}

write_query_comparison() { # outprefix ratio csv...
  local prefix=$1 ratio=$2
  shift 2
  if ! python3 "$BENCH_DIR/remote/run_queries.py" --report "$@" --ratio "$ratio" --seed "${SEED_VALUE:-1}" \
      --stats-output "$prefix.json" >"$prefix.md"; then
    bench_warn "could not write the comparison $prefix"
  fi
}

scenario_a() {
  bench_require_no_sysbench
  bench_event prepare_done 'source-direct'
  run_sysbench_phase source "$BENCH_SOURCE_PORT" bench "$SEED_VALUE"
}

scenario_b() {
  bench_require_no_sysbench
  bench_require_stand proxysql
  proxy_snapshot_rules
  bench_proxy_rules_disable
  bench_log 'ProxySQL query rules disabled for scenario B'
  bench_event prepare_done 'proxy-no-rules'
  run_sysbench_phase proxysql "$BENCH_PROXY_PORT" app "$SEED_VALUE"
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-b.tsv"
  if ! proxy_restore_rules; then
    bench_partial 'scenario B: the ProxySQL query rules were not restored (see proxy_rules_restored in meta)'
  fi
}

scenario_c() {
  local seed=$1 state
  bench_require_no_sysbench
  bench_require_stand proxysql
  proxy_require_rule
  # The preflight already removed a leftover rule 90; this is the last line of
  # defence before the OLTP measurement starts.
  state=$(bench_proxy_rule90_state)
  case $state in
    active) bench_die 'scenario C: the temporary catch-all rule 90 is active, so every SELECT that rule 1 does not match (the whole sysbench stream) would be routed to hostgroup 30 and the OLTP numbers would describe a hybrid route. Remove it with: DELETE FROM mysql_query_rules WHERE rule_id=90; LOAD MYSQL QUERY RULES TO RUNTIME.' ;;
    unknown) bench_warn 'scenario C: cannot read rule 90 from runtime_mysql_query_rules; the routing check covers the report queries only' ;;
  esac
  bench_event prepare_done 'proxy-rule-30'
  if ! proxy_route_check 30; then
    bench_die 'scenario C: the report query was not routed to hostgroup 30'
  fi
  oltp_with_reports C c 30 "$seed"
}

oltp_with_reports() {
  local name=$1 suffix=$2 expected=$3 seed=$4 reports_rc args
  bench_sysbench_target proxysql "$BENCH_PROXY_PORT" app
  if [ "$WARMUP" -gt 0 ]; then
    bench_event warmup_start
    bench_sysbench_run "$RUN_DIR/sysbench-warmup.txt" "$WARMUP" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
    bench_event warmup_end
  fi
  args=(run_queries.py --host proxysql --port "$BENCH_PROXY_PORT" --user app --database "$BENCH_DATABASE"
    --target proxy-reports --queries-dir "$BENCH_REMOTE_DIR/queries"
    --queries "$C_QUERIES" --repeats 1000 --warmup "$QUERY_WARMUP"
    --concurrency "$QUERY_CONCURRENCY" --duration "$DURATION")
  bench_remote_python "$BENCH_PASSWORD" "${args[@]}" \
    >"$RUN_DIR/queries-proxy-reports.csv" 2>"$RUN_DIR/queries-proxy-reports.log" &
  REPORTS_PID=$!
  bench_event measure_start
  bench_sysbench_run "$RUN_DIR/sysbench-measure.txt" "$DURATION" "$RATE" "$THREADS" oltp_read_write "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event load_end
  set +e
  wait "$REPORTS_PID"
  reports_rc=$?
  set -e
  REPORTS_PID=
  case $reports_rc in
    0) ;;
    3) bench_partial "scenario $name: the concurrent report stream reported query errors" ;;
    *) bench_warn "scenario $name: the concurrent report stream failed, see $RUN_DIR/queries-proxy-reports.log"; bench_partial "scenario $name: the concurrent report stream failed" ;;
  esac
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-$suffix.tsv"
  if ! proxy_verify_report_digests "$name" "$expected"; then
    bench_partial "scenario $name: some report queries did not reach hostgroup $expected"
  fi
}

scenario_f() {
  local seed=$1
  bench_require_no_sysbench
  bench_require_stand proxysql
  proxy_snapshot_rules
  bench_proxy_rules_disable
  bench_log 'ProxySQL query rules disabled for scenario F'
  bench_event prepare_done 'proxy-no-rules-reports'
  if ! proxy_route_check 10; then
    bench_die 'scenario F: with every query rule disabled the report query did not reach hostgroup 10'
  fi
  oltp_with_reports F f 10 "$seed"
  if ! proxy_restore_rules; then
    bench_partial 'scenario F: the ProxySQL query rules were not restored (see proxy_rules_restored in meta)'
  fi
}

scenario_d() {
  local rc bad
  bench_require_stand proxysql
  bench_event prepare_done 'replica-direct'
  bench_proxy_digest_reset
  PROXY_CATCHALL=1
  bench_proxy_catchall_add 30
  bench_event measure_start 'replica-direct-vs-proxy-routed'
  set +e
  run_reports_paired replica-direct replica "$BENCH_REPLICA_PORT" proxy-routed proxysql "$BENCH_PROXY_PORT" "$RUN_DIR/queries-paired-d.csv"
  rc=$?
  set -e
  case $rc in
    0) ;;
    3) bench_partial 'scenario D: the paired DuckDB query set reported query errors' ;;
    *) bench_warn "scenario D: the paired query set failed, see $RUN_DIR/queries-paired-d.csv.log"; bench_partial 'scenario D: the paired DuckDB query set failed' ;;
  esac
  write_query_comparison "$RUN_DIR/compare-proxy-vs-direct" proxy-routed/replica-direct "$RUN_DIR/queries-paired-d.csv"
  bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-d.tsv"
  bad=$(bench_proxy_sql "SELECT COUNT(*) FROM stats_mysql_query_digest WHERE hostgroup <> 30 AND digest_text LIKE 'SELECT%'" 2>/dev/null || true)
  case $bad in
    0) bench_meta_set route_ok 1; bench_meta_set route_detail 'all SELECT digests -> hostgroup 30' ;;
    '') bench_meta_set route_ok 0; bench_meta_set route_detail 'cannot read the digest table'; bench_warn 'scenario D: cannot read stats_mysql_query_digest'; bench_partial 'scenario D: the digest table is not readable' ;;
    *[!0-9]*) bench_meta_set route_ok 0; bench_meta_set route_detail "unexpected digest count '$bad'"; bench_partial 'scenario D: the digest check returned a non-numeric count' ;;
    *) bench_meta_set route_ok 0; bench_meta_set route_detail "$bad SELECT digest(s) outside hostgroup 30"; bench_warn "$bad SELECT digest(s) outside hostgroup 30 in scenario D"; bench_partial 'scenario D: some SELECT digests left hostgroup 30' ;;
  esac
  bench_proxy_catchall_remove
  PROXY_CATCHALL=0
  case $(bench_proxy_rule90_state) in
    absent|inactive) bench_meta_set proxy_rule90_removed 1 ;;
    *) bench_meta_set proxy_rule90_removed 0; bench_partial 'scenario D: the temporary catch-all rule 90 is still active after the run; a later scenario C would measure a hybrid route' ;;
  esac
}

scenario_e() {
  local rc
  bench_event prepare_done 'source-direct'
  if [ "$E_VIA_PROXY" -eq 1 ]; then
    bench_require_stand proxysql
    proxy_snapshot_rules
    bench_proxy_rules_disable
    bench_log 'ProxySQL query rules disabled for the E proxy comparison'
    set +e
    run_reports_paired source-direct source "$BENCH_SOURCE_PORT" proxy-via-source proxysql "$BENCH_PROXY_PORT" "$RUN_DIR/queries-paired-e.csv"
    rc=$?
    set -e
    case $rc in
      0) ;;
      3) bench_partial 'scenario E: the paired InnoDB query set reported query errors' ;;
      *) bench_warn "scenario E: the paired query set failed, see $RUN_DIR/queries-paired-e.csv.log"; bench_partial 'scenario E: the paired InnoDB query set failed' ;;
    esac
    write_query_comparison "$RUN_DIR/compare-proxy-vs-direct" proxy-via-source/source-direct "$RUN_DIR/queries-paired-e.csv"
    bench_proxy_digest_dump "$RUN_DIR/proxysql-digest-e.tsv"
    if ! proxy_restore_rules; then
      bench_partial 'scenario E: the ProxySQL query rules were not restored (see proxy_rules_restored in meta)'
    fi
  else
    set +e
    run_reports source-direct source "$BENCH_SOURCE_PORT" "$RUN_DIR/queries-source-direct.csv" "" "$REPEATS" 0
    rc=$?
    set -e
    case $rc in
      0) ;;
      3) bench_partial 'scenario E: the direct InnoDB query set reported query errors' ;;
      *) bench_die 'scenario E: the direct InnoDB query set failed' ;;
    esac
  fi
}

run_one() { # scenario run_index label_dir
  local scenario=$1 run_index=$2 label_dir=$3
  RUN_INDEX=$run_index
  RUN_DIR="$label_dir/run-$run_index"
  BENCH_RUN_DIR=$RUN_DIR
  BENCH_RUN_STATUS=ok
  BENCH_PARTIAL_REASONS=()
  REPORTS_PID=
  mkdir -p "$RUN_DIR"
  : >"$RUN_DIR/meta.env"
  bench_event_reset
  SEED_VALUE=${SEED:-$(( $(date +%s) + run_index ))}
  bench_meta_set label "$BASE_LABEL"
  bench_meta_set scenario "$scenario"
  bench_meta_set scenario_title "$(scenario_title "$scenario")"
  bench_meta_set run "$run_index"
  bench_meta_set started_at "$(bench_iso_utc)"
  bench_meta_set bench_harness "bench/run_proxysql.sh"
  bench_meta_set rate "$RATE"
  bench_meta_set duration "$DURATION"
  bench_meta_set warmup "$WARMUP"
  bench_meta_set threads "$THREADS"
  bench_meta_set tables "$TABLES"
  bench_meta_set table_size_requested "$TABLE_SIZE"
  bench_meta_fixture_facts
  # Only written when the preflight actually examined rule 90 (scenarios that
  # do not touch ProxySQL never look at it).
  if [ -n "${BENCH_RULE90_LEFTOVER:-}" ]; then
    bench_meta_set proxy_rule90_leftover "$BENCH_RULE90_LEFTOVER"
  fi
  # Only the scenarios that drive sysbench against the source depend on
  # --table-size; D only reads the replica.
  case $scenario in
    a|b|c|e|f) bench_check_fixture_size "$TABLE_SIZE" ;;
  esac
  bench_meta_set scenario_order "$(scenario_order "$run_index" | tr '\n' ' ' | sed 's/ $//')"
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
    f) scenario_f "$SEED_VALUE" ;;
  esac
  bench_event collect_start
  bench_event collect_done
  bench_meta_set finished_at "$(bench_iso_utc)"
  bench_meta_set status "$BENCH_RUN_STATUS"
  bench_meta_flush
  if ! python3 "$BENCH_DIR/summarize.py" "$RUN_DIR" --quiet; then
    bench_partial 'summarize.py failed for this run'
    bench_meta_set status "$BENCH_RUN_STATUS"
    bench_meta_flush || true
  fi
  BENCH_RUN_DIR=
  bench_remote_cleanup
  if [ "$BENCH_RUN_STATUS" != ok ]; then FINAL_RC=3; fi
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  bench_cleanup_sysbench || true
  if [ -n "${REPORTS_PID:-}" ] && kill -0 "$REPORTS_PID" 2>/dev/null; then
    kill "$REPORTS_PID" 2>/dev/null || true
    wait "$REPORTS_PID" 2>/dev/null || true
  fi
  if bench_container_running "$BENCH_CLIENT_CONTAINER"; then
    "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" pkill -f '/remote/run_queries.py' >/dev/null 2>&1 || true
  fi
  proxy_restore_rules || true
  if [ -n "${BENCH_RUN_DIR:-}" ] && [ -d "$BENCH_RUN_DIR" ]; then
    bench_meta_set finished_at "$(bench_iso_utc)"
    bench_meta_set status "$(bench_status_from_rc "$rc")"
    bench_meta_flush || true
  fi
  bench_remote_cleanup || true
  bench_lock_release || true
  exit "$rc"
}

preflight() {
  local scenario need_proxy=0
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a) bench_require_stand source client ;;
      b) bench_require_stand source client proxysql ;;
      c) bench_require_stand source replica client proxysql ;;
      d) bench_require_stand replica client proxysql ;;
      e) bench_require_stand source client ;;
      f) bench_require_stand source client proxysql ;;
    esac
  done
  if [ "$E_VIA_PROXY" -eq 1 ]; then bench_require_stand proxysql; fi
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      b|c|d|f) need_proxy=1 ;;
    esac
  done
  if [ "$E_VIA_PROXY" -eq 1 ]; then need_proxy=1; fi
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      a|b|c|e|f) bench_require_source_fixture "$TABLES" ;;
    esac
    case $scenario in
      c|d) bench_require_replica_fixture "$TABLES" ;;
    esac
    case $scenario in
      a|b|c|f) bench_require_no_sysbench ;;
    esac
  done
  # Scenario D needs no source container; only measure the fixture when the
  # source is part of the selected scenarios.
  if bench_container_running "$BENCH_SOURCE_CONTAINER"; then
    bench_measure_source_fixture
  fi
  # Repair the state a killed scenario D leaves behind before any scenario
  # measures routing.
  if [ "$need_proxy" -eq 1 ]; then
    cleanup_leftover_catchall
  fi
}

export BENCH_CEILING_NONFATAL=1
BENCH_LABEL=$LABEL
bench_set_command "${BENCH_ORIGINAL_ARGS[@]+"${BENCH_ORIGINAL_ARGS[@]}"}"
bench_lock_acquire "$BENCH_FORCE_LOCK"
trap cleanup EXIT INT TERM
bench_prepare_base_dir "$BASE_DIR"
preflight

label_dir_of() { # scenario
  if [ ${#SCENARIOS[@]} -eq 1 ]; then
    printf '%s' "$BASE_DIR"
  else
    printf '%s' "$BASE_DIR/$1"
  fi
}

# Every repeat runs all scenarios, and every second repeat runs them in reverse
# (A B C D E, then E D C B A), so a drift of the host or the disk does not
# always land on the same scenario and a B-vs-C comparison sees both orders.
for scenario in "${SCENARIOS[@]}"; do
  mkdir -p "$(label_dir_of "$scenario")"
done
for RUN_INDEX in $(seq 1 "$RUNS"); do
  for scenario in $(scenario_order "$RUN_INDEX"); do
    run_one "$scenario" "$RUN_INDEX" "$(label_dir_of "$scenario")"
  done
done
for scenario in "${SCENARIOS[@]}"; do
  if ! python3 "$BENCH_DIR/summarize.py" "$(label_dir_of "$scenario")" --quiet; then
    bench_warn 'summarize.py failed for this label'
    FINAL_RC=3
  fi
done

engine_csvs=()
for scenario in d e; do
  for candidate in ${SCENARIOS[@]+"${SCENARIOS[@]}"}; do
    if [ "$candidate" = "$scenario" ]; then
      for RUN_INDEX in $(seq 1 "$RUNS"); do
        for csv in "$(label_dir_of "$scenario")/run-$RUN_INDEX"/queries-*.csv; do
          if [ -f "$csv" ]; then engine_csvs+=("$csv"); fi
        done
      done
    fi
  done
done
if [ ${#engine_csvs[@]} -gt 1 ]; then
  write_query_comparison "$BASE_DIR/compare-innodb-vs-duckdb" source-direct/replica-direct "${engine_csvs[@]}"
fi

if [ ${#SCENARIOS[@]} -gt 1 ]; then
  {
    printf '# %s: сводки по сценариям\n\n' "$BASE_LABEL"
    printf 'Каждый сценарий лежит в своём подкаталоге.\n\n'
    for scenario in "${SCENARIOS[@]}"; do
      printf '* [%s](%s/summary.md)\n' "$scenario" "$scenario"
    done
  } >"$BASE_DIR/summary.md"
fi

bench_log "done: $BASE_DIR (exit $FINAL_RC)"
exit "$FINAL_RC"
