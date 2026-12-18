#!/usr/bin/env bash
# CDC apply-speed scenarios against the local docker stand.
#
# Scenarios:
#   live   sysbench writes to the source at a fixed rate, CDC applies; the run
#          measures apply tx/s, visibility lag and the catch-up after the load.
#   drain  the CDC backlog is accumulated with duckdb_cdc_apply_hold=ON, then
#          the hold is released and the drain rate is measured.
#   paced  the backlog is released at duckdb_cdc_reader_max_tps, so the run
#          checks whether the achieved apply rate follows the requested pace.
#
# Every run: prepare -> warmup/fill -> measurement -> collect. Raw data and
# the summary are written to local/artifacts/bench/<label>/.
#
# Exit codes: 0 ok, 1 failed, 2 usage error, 3 partial run (artifacts exist but
# at least one promise of the run did not hold), 75 another run holds the lock.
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
RATE=1000
THREADS=8
TABLES=8
TABLE_SIZE=100000
FILL_SECONDS=60
FILL_RATE=0
PACE=20000
STEADY_RATE=800
CATCHUP_TIMEOUT=900
PREPARE_TIMEOUT=300
DRAIN_TIMEOUT=1800
SETTLE_TIMEOUT=30
ENABLE_CDC=0
SET_OVERRIDES=()
SET_OVERRIDE_NAMES=()
SET_OVERRIDE_OLD=()
CREATE_FIXTURE=0
FORCE_FIXTURE=0
CONTEXT=
ENV_FILE=
ARTIFACTS=
SEED=
LIVE_WORKLOAD=oltp_read_write
FILL_WORKLOAD=oltp_write_only
FINAL_RC=0

usage() {
  cat <<'EOF'
Usage: run_cdc_apply.sh [options]

Run one or more CDC apply-speed scenarios and write raw artifacts plus a
summary to local/artifacts/bench/<label>/.

Scenarios:
  --scenario NAME     live | drain | paced | steady | all (repeatable, default: live)
  --runs N            repetitions of each scenario (default: 1)
  --label NAME        artifact label, letters/digits/._- only
                      (default: cdc-<timestamp>); with several scenarios each
                      gets <label>/<scenario>. An existing non-empty label
                      directory is refused unless --force-label is given.
  --force-label       replace an existing artifact directory with this label

Load parameters:
  --duration SEC      live measurement window (default: 60)
  --warmup SEC        excluded warmup before the live measurement (default: 10)
  --rate N            sysbench rate for the live scenario, 0 = max (default: 1000)
  --threads N         sysbench threads (default: 8)
  --tables N          sbtest tables (default: 8)
  --table-size N      rows per table requested from sysbench (default: 100000)
  --workload NAME     live sysbench workload (default: oltp_read_write)
  --fill-workload NAME  drain/paced backlog workload (default: oltp_write_only)
  --fill-seconds SEC  backlog fill time for drain/paced (default: 60)
  --fill-rate N       fill rate, 0 = max (default: 0)
  --pace N            duckdb_cdc_reader_max_tps for paced (default: 20000)
  --steady-rate N     source rate for steady; must stay below the reader limit (default: 800)
  --seed N            sysbench rand seed (default: timestamp + run number)

Timeouts and safety:
  --prepare-timeout SEC   max wait for an idle CDC before a run (default: 300)
  --catchup-timeout SEC   max wait for the post-load catch-up (default: 900)
  --drain-timeout SEC     max wait for a backlog to clear (default: 1800)
  --settle-timeout SEC    max wait for the reader to reach the source binlog head after the
                          fill (default: 30); a drain released before that is partial
  --create-fixture        run sysbench prepare when the source fixture is missing
  --force-fixture         drop a partial sbtest fixture with sysbench cleanup
                          and prepare it again (destructive)
  --enable-cdc            SET GLOBAL duckdb_cdc_enabled=ON when it is off;
                          the previous value is restored on exit
  --set NAME=VALUE      set a plugin variable for the whole run (repeatable),
                       e.g. --set duckdb_cdc_exp_dedup_batch=ON; the previous
                       value is restored on exit and recorded in meta.json
  --keep-hold             leave the CDC hold/pacing as the last run set them
  --keep-remote           keep the helpers copied into the client container
  --force                 take over a lock whose owner cannot be verified on
                          this host (a live run is never overridden)

Stand and output:
  --artifacts DIR     artifact root (default: local/artifacts/bench)
  --env-file FILE     stand credentials (default: local/.env)
  --context NAME      docker context (default: DOCKER_CONTEXT or local docker)
  --check             read-only prerequisite check, no load
  --dry-run           print the plan and exit without touching the stand
  -h, --help          show this help

Exit codes:
  0   every run finished with status "ok"
  1   a run failed (status "failed", see run.log and meta.json)
  2   usage error
  3   a run is usable but partial (status "partial": query errors, a timed-out
      catch-up or drain, an ineffective hold, a drain released before the reader
      had the whole fill, a reader left behind the source binlog head,
      summarize.py failure)
  75  another harness process holds the stand lock

Examples:
  bench/run_cdc_apply.sh --scenario live --rate 2000 --duration 120 --runs 3
  bench/run_cdc_apply.sh --scenario drain --fill-seconds 120 --runs 2
  bench/run_cdc_apply.sh --scenario paced --pace 60000 --duration 300
  bench/run_cdc_apply.sh --scenario all --runs 1 --check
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
    --fill-seconds) [ $# -ge 2 ] || bench_usage_error '--fill-seconds needs a value'; FILL_SECONDS=$2; shift ;;
    --fill-rate) [ $# -ge 2 ] || bench_usage_error '--fill-rate needs a value'; FILL_RATE=$2; shift ;;
    --pace) [ $# -ge 2 ] || bench_usage_error '--pace needs a value'; PACE=$2; shift ;;
    --steady-rate) [ $# -ge 2 ] || bench_usage_error '--steady-rate needs a value'; STEADY_RATE=$2; shift ;;
    --steady-rate=*) STEADY_RATE="${1#*=}" ;;
    --seed) [ $# -ge 2 ] || bench_usage_error '--seed needs a value'; SEED=$2; shift ;;
    --workload) [ $# -ge 2 ] || bench_usage_error '--workload needs a value'; LIVE_WORKLOAD=$2; shift ;;
    --fill-workload) [ $# -ge 2 ] || bench_usage_error '--fill-workload needs a value'; FILL_WORKLOAD=$2; shift ;;
    --prepare-timeout) [ $# -ge 2 ] || bench_usage_error '--prepare-timeout needs a value'; PREPARE_TIMEOUT=$2; shift ;;
    --catchup-timeout) [ $# -ge 2 ] || bench_usage_error '--catchup-timeout needs a value'; CATCHUP_TIMEOUT=$2; shift ;;
    --drain-timeout) [ $# -ge 2 ] || bench_usage_error '--drain-timeout needs a value'; DRAIN_TIMEOUT=$2; shift ;;
    --settle-timeout) [ $# -ge 2 ] || bench_usage_error '--settle-timeout needs a value'; SETTLE_TIMEOUT=$2; shift ;;
    --create-fixture) CREATE_FIXTURE=1 ;;
    --force-fixture) FORCE_FIXTURE=1 ;;
    --set) [ $# -ge 2 ] || bench_usage_error '--set needs NAME=VALUE'; SET_OVERRIDES+=("$2"); shift ;;
    --set=*) SET_OVERRIDES+=("${1#*=}") ;;
    --enable-cdc) ENABLE_CDC=1 ;;
    --keep-hold) BENCH_KEEP_HOLD=1 ;;
    --keep-remote) BENCH_KEEP_REMOTE=1 ;;
    --force) BENCH_FORCE_LOCK=1 ;;
    --force-label) BENCH_FORCE_LABEL=1 ;;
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
bench_require_positive "$FILL_SECONDS" --fill-seconds
bench_require_uint "$FILL_RATE" --fill-rate
bench_require_positive "$PACE" --pace
bench_require_positive "$PREPARE_TIMEOUT" --prepare-timeout
bench_require_positive "$CATCHUP_TIMEOUT" --catchup-timeout
bench_require_positive "$DRAIN_TIMEOUT" --drain-timeout
bench_require_positive "$SETTLE_TIMEOUT" --settle-timeout
bench_require_positive "$STEADY_RATE" --steady-rate
if [ -n "$SEED" ]; then bench_require_uint "$SEED" --seed; fi

add_scenario() {
  local candidate=$1 existing
  case $candidate in
    live|drain|paced|steady) ;;
    *) bench_usage_error "unknown scenario: $candidate (expected live, drain, paced, steady or all)" ;;
  esac
  for existing in ${SCENARIOS[@]+"${SCENARIOS[@]}"}; do
    if [ "$existing" = "$candidate" ]; then return 0; fi
  done
  SCENARIOS+=("$candidate")
}

if [ ${#SCENARIO_ARGS[@]} -eq 0 ]; then
  add_scenario live
else
  for item in "${SCENARIO_ARGS[@]}"; do
    case $item in
      all) add_scenario live; add_scenario drain; add_scenario paced ;;
      *) add_scenario "$item" ;;
    esac
  done
fi

if [ -z "$LABEL" ]; then LABEL="cdc-$(date +%Y%m%d-%H%M%S)"; fi
bench_validate_label "$LABEL"
BASE_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"
BASE_LABEL="$LABEL"

print_plan() {
  local scenario
  cat <<EOF
DRY-RUN: no container is touched.
scenarios:   $(printf '%s ' "${SCENARIOS[@]}")
runs:        $RUNS
label:       $LABEL
artifacts:   $BASE_DIR
env file:    $BENCH_ENV_FILE
containers:  source=$BENCH_SOURCE_CONTAINER replica=$BENCH_REPLICA_CONTAINER client=$BENCH_CLIENT_CONTAINER
phases per run:
EOF
  for scenario in "${SCENARIOS[@]}"; do
    case $scenario in
      live) echo "  live:  prepare (CDC idle) -> warmup ${WARMUP}s sysbench ${LIVE_WORKLOAD} @ ${RATE} tx/s -> measure ${DURATION}s -> catch-up (<= ${CATCHUP_TIMEOUT}s) -> collect" ;;
      drain) echo "  drain: prepare -> fill ${FILL_SECONDS}s at rate ${FILL_RATE} with duckdb_cdc_apply_hold=ON -> release -> drain (<= ${DRAIN_TIMEOUT}s) -> collect" ;;
      paced) echo "  paced: prepare -> fill ${FILL_SECONDS}s at rate ${FILL_RATE} -> release at duckdb_cdc_reader_max_tps=${PACE} -> drain (<= ${DRAIN_TIMEOUT}s) -> collect" ;;
      steady) echo "  steady: prepare -> hold the reader at ${STEADY_RATE}*2 tx/s -> sysbench ${DURATION}s at rate ${STEADY_RATE} -> backlog must stay flat -> collect" ;;
    esac
  done
  if [ ${#SCENARIOS[@]} -eq 1 ]; then
    echo "output:      $BASE_DIR/run-<n>/{samples.csv,sysbench-*.txt,summary.md,summary.csv}"
  else
    echo "output:      $BASE_DIR/<scenario>/run-<n>/{samples.csv,sysbench-*.txt,summary.md,summary.csv}"
  fi
  cat <<EOF
counters sampled once a second: SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'
fixture:     requested table size ${TABLE_SIZE}; the measured row counts are written to meta.json
EOF
  cat <<EOF
lock:        one harness run per stand; a second invocation exits 75
EOF
}

if [ "$BENCH_DRY_RUN" -eq 1 ]; then
  print_plan
  exit 0
fi

bench_load_env db monitor

CHECKS_FAILED=0
check_pass() { printf 'PASS  %s\n' "$*"; }
check_fail() { printf 'FAIL  %s\n' "$*"; CHECKS_FAILED=$((CHECKS_FAILED + 1)); }
check_note() { printf 'NOTE  %s\n' "$*"; }

run_checks() {
  local service container count plugin enabled value name rows
  printf '== containers\n'
  for service in source replica client; do
    case $service in
      source) container=$BENCH_SOURCE_CONTAINER ;;
      replica) container=$BENCH_REPLICA_CONTAINER ;;
      client) container=$BENCH_CLIENT_CONTAINER ;;
    esac
    if bench_container_running "$container"; then check_pass "$container is running"; else check_fail "$container is not running"; fi
  done
  printf '== credentials\n'
  if [ -r "$BENCH_ENV_FILE" ]; then check_pass "$BENCH_ENV_FILE is readable"; else check_fail "$BENCH_ENV_FILE is missing"; fi
  printf '== fixtures\n'
  count=$(bench_source_fixture_tables)
  case $count in
    ''|*[!0-9]*) check_fail 'cannot inspect source fixture' ;;
    *) if [ "$count" -ge "$TABLES" ]; then check_pass "source: $count InnoDB sbtest tables"; else check_fail "source: $count InnoDB sbtest tables, need $TABLES"; fi ;;
  esac
  # sysbench writes ids 1..--table-size: a smaller fixture silently turns
  # updates and point selects into no-ops and shrinks the binlog the CDC reads.
  rows=$(bench_source_sql "SELECT COUNT(*) FROM \`$BENCH_DATABASE\`.sbtest1" 2>/dev/null || true)
  case $(bench_fixture_size_verdict "$rows" "$TABLE_SIZE") in
    ok) check_pass "source: sbtest1 has $rows rows, matches --table-size $TABLE_SIZE" ;;
    short) check_fail "source: sbtest1 has $rows rows but --table-size $TABLE_SIZE: sysbench would update ids that do not exist; pass --table-size $rows or rebuild the fixture" ;;
    long) check_note "source: sbtest1 has $rows rows, more than --table-size $TABLE_SIZE: the load touches ids 1..$TABLE_SIZE only" ;;
    *) check_fail 'cannot count the rows of source sbtest1' ;;
  esac
  count=$(bench_replica_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'DuckDB'" 2>/dev/null || true)
  case $count in
    ''|*[!0-9]*) check_fail 'cannot inspect replica fixture' ;;
    *) if [ "$count" -ge "$TABLES" ]; then check_pass "replica: $count DuckDB sbtest tables"; else check_fail "replica: $count DuckDB sbtest tables, need $TABLES (CDC snapshot)"; fi ;;
  esac
  printf '== cdc module\n'
  plugin=$(bench_replica_sql "SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME = 'DUCKDB_CDC'" 2>/dev/null || true)
  case $plugin in
    ACTIVE) check_pass 'DUCKDB_CDC is ACTIVE' ;;
    '') check_fail 'DUCKDB_CDC is not loaded' ;;
    *) check_fail "DUCKDB_CDC status is $plugin" ;;
  esac
  enabled=$(bench_replica_sql "SELECT @@global.duckdb_cdc_enabled" 2>/dev/null || true)
  case $enabled in
    1) check_pass 'duckdb_cdc_enabled=1' ;;
    '') check_fail 'duckdb_cdc_enabled is not exposed' ;;
    *) check_fail "duckdb_cdc_enabled=$enabled (use --enable-cdc or the cdc_plugin ansible role)" ;;
  esac
  value=$(bench_cdc_value Duckdb_cdc_state 2>/dev/null || true)
  case $value in
    RUNNING) check_pass 'Duckdb_cdc_state=RUNNING' ;;
    ERROR) check_fail "CDC error: $(bench_cdc_value Duckdb_cdc_error 2>/dev/null || true)" ;;
    STOPPED) check_fail 'Duckdb_cdc_state=STOPPED' ;;
    '') check_fail 'Duckdb_cdc_state is missing' ;;
    *) check_pass "Duckdb_cdc_state=$value" ;;
  esac
  printf '== cdc status variables\n'
  if name=$(bench_cdc_pick Duckdb_cdc_backlog_records Duckdb_cdc_pending_records); then
    check_pass "backlog metric: $name=$(bench_cdc_value "$name" 2>/dev/null || true)"
    if [ "$name" = Duckdb_cdc_pending_records ]; then
      check_note 'this build has no Duckdb_cdc_backlog_records; the harness falls back to Duckdb_cdc_pending_records'
    fi
  else
    check_fail 'neither Duckdb_cdc_backlog_records nor Duckdb_cdc_pending_records is exposed'
  fi
  if name=$(bench_cdc_pick Duckdb_cdc_src_transactions Duckdb_cdc_received); then
    check_pass "source metric: $name=$(bench_cdc_value "$name" 2>/dev/null || true)"
  else
    check_fail 'neither Duckdb_cdc_src_transactions nor Duckdb_cdc_received is exposed'
  fi
  value=$(bench_cdc_value Duckdb_cdc_applied 2>/dev/null || true)
  if [ -n "$value" ]; then check_pass "Duckdb_cdc_applied=$value"; else check_fail 'Duckdb_cdc_applied is missing'; fi
  for scenario in "${SCENARIOS[@]}"; do
    if [ "$scenario" = live ]; then continue; fi
    value=$(bench_cdc_setting duckdb_cdc_apply_hold 2>/dev/null || true)
    if [ -n "$value" ]; then check_pass 'duckdb_cdc_apply_hold exists'; else check_fail 'duckdb_cdc_apply_hold is not exposed'; fi
    value=$(bench_cdc_setting duckdb_cdc_reader_max_tps 2>/dev/null || true)
    if [ -n "$value" ]; then check_pass 'duckdb_cdc_reader_max_tps exists'; else check_fail 'duckdb_cdc_reader_max_tps is not exposed'; fi
  done
  printf '\n%s check(s) failed\n' "$CHECKS_FAILED"
  return "$CHECKS_FAILED"
}

if [ "$BENCH_CHECK_ONLY" -eq 1 ]; then
  if run_checks; then exit 0; else exit 1; fi
fi

record_status() { # file
  { printf '# variable\tvalue\n'; bench_cdc_status; } >"$1"
}

record_settings() { # file
  {
    bench_replica_sql "SHOW VARIABLES LIKE 'duckdb%'"
    bench_replica_sql "SHOW VARIABLES WHERE Variable_name IN ('innodb_buffer_pool_size','innodb_flush_log_at_trx_commit','sync_binlog','log_bin','binlog_format','max_connections','sql_mode','transaction_isolation','server_id')"
  } >"$1"
}

ensure_source_fixture() {
  local count missing
  count=$(bench_source_fixture_tables)
  case $count in ''|*[!0-9]*) bench_die 'cannot inspect the source fixture' ;; esac
  missing=$(bench_source_fixture_missing "$TABLES")
  if [ -z "$missing" ]; then
    bench_log "source fixture present: $count InnoDB sbtest tables"
    return 0
  fi
  if [ "$count" -gt 0 ]; then
    if [ "$FORCE_FIXTURE" -ne 1 ]; then
      bench_die "source fixture is partial: $count of $TABLES InnoDB sbtest tables exist, missing:$missing. sysbench prepare cannot extend a partial fixture safely; rerun with --force-fixture to drop the sbtest tables with sysbench cleanup and create them again."
    fi
    bench_log "source fixture is partial (missing:$missing); --force-fixture drops and recreates the sbtest tables"
    bench_sysbench_target source "$BENCH_SOURCE_PORT" bench
    bench_sysbench_cleanup "$BASE_DIR/sysbench-cleanup.txt" "$FILL_WORKLOAD" "$TABLES" "$TABLE_SIZE"
  elif [ "$CREATE_FIXTURE" -ne 1 ] && [ "$FORCE_FIXTURE" -ne 1 ]; then
    bench_die "source has no InnoDB sbtest tables; add --create-fixture or prepare the fixture with sysbench"
  fi
  bench_sysbench_target source "$BENCH_SOURCE_PORT" bench
  bench_sysbench_prepare "$BASE_DIR/sysbench-prepare.txt" "$FILL_WORKLOAD" "$TABLES" "$TABLE_SIZE"
  missing=$(bench_source_fixture_missing "$TABLES")
  if [ -n "$missing" ]; then
    bench_die "sysbench prepare did not create:$missing"
  fi
}

preflight() {
  local scenario value
  bench_require_stand source replica client
  ensure_source_fixture
  bench_measure_source_fixture
  bench_require_replica_fixture "$TABLES"
  BENCH_CDC_ENABLED_BEFORE=$(bench_replica_sql "SELECT @@global.duckdb_cdc_enabled" 2>/dev/null || true)
  if [ "$ENABLE_CDC" -eq 1 ] && [ "$BENCH_CDC_ENABLED_BEFORE" != 1 ]; then
    bench_log 'enabling CDC: SET GLOBAL duckdb_cdc_enabled=ON'
    if ! bench_replica_sql 'SET GLOBAL duckdb_cdc_enabled=ON' >/dev/null 2>&1; then
      bench_die 'cannot enable CDC: duckdb_cdc_enabled is not exposed, the module is not loaded'
    fi
    BENCH_CDC_ENABLED_BY_US=1
    sleep 3
    bench_cdc_names_reset
  fi
  bench_require_cdc
  bench_cdc_names_reset
  bench_cdc_require_metrics
  bench_cdc_pacing_snapshot
  for scenario in "${SCENARIOS[@]}"; do
    if [ "$scenario" = live ]; then continue; fi
    value=$(bench_cdc_setting duckdb_cdc_apply_hold 2>/dev/null || true)
    if [ -z "$value" ]; then bench_die "the $scenario scenario needs duckdb_cdc_apply_hold, but the replica does not expose it"; fi
    value=$(bench_cdc_setting duckdb_cdc_reader_max_tps 2>/dev/null || true)
    if [ -z "$value" ]; then bench_die "the $scenario scenario needs duckdb_cdc_reader_max_tps, but the replica does not expose it"; fi
  done
  bench_require_no_sysbench
}

prepare_run() {
  local gate_rc=0
  bench_require_no_sysbench
  bench_meta_set pacing_before_hold "${BENCH_PACING_BEFORE_HOLD:-unknown}"
  bench_meta_set pacing_before_pace "${BENCH_PACING_BEFORE_PACE:-unknown}"
  bench_cdc_reset_pacing
  bench_cdc_wait_caught_up "$PREPARE_TIMEOUT" || gate_rc=$?
  bench_meta_set prepare_gate "$BENCH_CDC_GATE"
  case $gate_rc in
    0) ;;
    2) bench_partial "the reader was behind the source binlog head before the run and did not move ($BENCH_CDC_GATE_DETAIL)" ;;
    *) bench_die 'CDC did not become idle before the run; check Duckdb_cdc_state and the backlog metric' ;;
  esac
  if [ "$BENCH_CDC_GATE" = unverified ]; then
    bench_warn 'the reader position could not be compared with the source binlog head; the idle check used the backlog counters only'
  fi
  record_status "$RUN_DIR/status-prepare.txt"
  record_settings "$RUN_DIR/settings-replica.txt"
}

run_live() {
  local sampler_seconds seed gate_rc=0
  sampler_seconds=$((WARMUP + DURATION + CATCHUP_TIMEOUT + 120))
  seed=${SEED:-$(( $(date +%s) + RUN_INDEX ))}
  bench_meta_set seed "$seed"
  bench_sysbench_target source "$BENCH_SOURCE_PORT" bench
  bench_start_sampler "$sampler_seconds" 1
  if [ "$WARMUP" -gt 0 ]; then
    bench_event warmup_start
    bench_sysbench_run "$RUN_DIR/sysbench-warmup.txt" "$WARMUP" "$RATE" "$THREADS" "$LIVE_WORKLOAD" "$TABLES" "$TABLE_SIZE" "$seed"
    bench_event warmup_end
  fi
  bench_event measure_start
  bench_sysbench_run "$RUN_DIR/sysbench-measure.txt" "$DURATION" "$RATE" "$THREADS" "$LIVE_WORKLOAD" "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event load_end
  bench_cdc_check_state
  bench_cdc_wait_caught_up "$CATCHUP_TIMEOUT" || gate_rc=$?
  bench_meta_set catchup_gate "$BENCH_CDC_GATE"
  case $gate_rc in
    0)
      bench_event caught_up
      if [ "$BENCH_CDC_GATE" = unverified ]; then
        bench_warn 'the reader position could not be compared with the source binlog head; caught_up rests on the backlog counters only'
      fi
      ;;
    2)
      bench_partial "the reader stopped behind the source binlog head after the load ($BENCH_CDC_GATE_DETAIL)"
      ;;
    *)
      bench_partial 'CDC did not catch up before --catchup-timeout'
      bench_meta_set catchup_timeout 1
      ;;
  esac
  bench_stop_sampler
}

settle_backlog() { # timeout_seconds
  local rc=0
  bench_cdc_wait_caught_up "${1:-30}" received || rc=$?
  bench_meta_set settle_gate "$BENCH_CDC_GATE"
  return "$rc"
}

fill_backlog() {
  local seed reader_limit=${1:-0}
  seed=${SEED:-$(( $(date +%s) + RUN_INDEX ))}
  bench_meta_set seed "$seed"
  bench_sysbench_target source "$BENCH_SOURCE_PORT" bench
  bench_cdc_set duckdb_cdc_reader_max_tps "$reader_limit"
  bench_cdc_set duckdb_cdc_apply_hold ON
  bench_event fill_start
  bench_sysbench_run "$RUN_DIR/sysbench-fill.txt" "$FILL_SECONDS" "$FILL_RATE" "$THREADS" "$FILL_WORKLOAD" "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event fill_end
  if settle_backlog "$SETTLE_TIMEOUT"; then
    bench_meta_set backlog_settled 1
  else
    bench_meta_set backlog_settled 0
    if [ "$reader_limit" -gt 0 ]; then
      bench_warn 'the paced reader is still behind the source after the fill; the rest is read during the replay'
    else
      bench_partial 'the reader had not received the whole fill before the release (--settle-timeout); the drain window also contains reading from the source'
    fi
  fi
}

run_drain() {
  local sampler_seconds applied_before applied_after backlog delta
  sampler_seconds=$((FILL_SECONDS + DRAIN_TIMEOUT + 180))
  bench_start_sampler "$sampler_seconds" 1
  applied_before=$(bench_cdc_applied)
  fill_backlog
  applied_after=$(bench_cdc_applied)
  delta=$((applied_after - applied_before))
  bench_meta_set fill_applied_delta "$delta"
  if [ "$delta" -gt 0 ]; then
    bench_warn 'apply moved during the fill: duckdb_cdc_apply_hold=ON did not freeze the apply path'
    bench_meta_set hold_effective 0
    bench_partial 'duckdb_cdc_apply_hold did not freeze the apply path'
  else
    bench_meta_set hold_effective 1
  fi
  backlog=$(bench_cdc_backlog)
  bench_meta_set backlog_at_release "$backlog"
  if [ "$backlog" -eq 0 ]; then
    bench_warn 'no backlog was accumulated during the fill; the drain window will be empty'
    bench_partial 'no backlog was accumulated during the fill'
  fi
  bench_cdc_release_hold
  if bench_wait_backlog_zero "$DRAIN_TIMEOUT"; then
    bench_event cleared
    bench_meta_set cleared 1
  else
    bench_meta_set cleared 0
    bench_warn 'the backlog did not clear before --drain-timeout; the achieved rate is still reported'
    bench_partial 'the backlog did not clear before --drain-timeout'
  fi
  bench_stop_sampler
}


run_steady() {
  # Steady state: the source generates below the reader limit, so the backlog
  # should stay flat and the apply path runs continuously. This is the scenario
  # that answers "does rate T hold", unlike paced, which drains a backlog.
  local sampler_seconds seed reader_limit backlog_first backlog_last peak
  sampler_seconds=$((WARMUP + DURATION + 180))
  reader_limit=$((STEADY_RATE * 2))
  seed=${SEED:-$(( $(date +%s) + RUN_INDEX ))}
  bench_meta_set seed "$seed"
  bench_meta_set steady_rate "$STEADY_RATE"
  bench_meta_set reader_limit "$reader_limit"
  bench_cdc_set duckdb_cdc_reader_max_tps "$reader_limit"
  bench_cdc_set duckdb_cdc_apply_hold OFF
  bench_sysbench_target source "$BENCH_SOURCE_PORT" bench
  bench_start_sampler "$sampler_seconds" 1
  if [ "$WARMUP" -gt 0 ]; then
    bench_event warmup_start
    bench_sysbench_run "$RUN_DIR/sysbench-warmup.txt" "$WARMUP" "$STEADY_RATE" "$THREADS" "$LIVE_WORKLOAD" "$TABLES" "$TABLE_SIZE" "$seed"
    bench_event warmup_end
  fi
  backlog_first=$(bench_cdc_backlog)
  seed=${SEED:-$seed}
  bench_event measure_start
  bench_sysbench_run "$RUN_DIR/sysbench-measure.txt" "$DURATION" "$STEADY_RATE" "$THREADS" "$LIVE_WORKLOAD" "$TABLES" "$TABLE_SIZE" "$seed"
  bench_event load_end
  backlog_last=$(bench_cdc_backlog)
  local peak_col
  peak_col=$(bench_cdc_pick Duckdb_cdc_backlog_records Duckdb_cdc_pending_records 2>/dev/null || echo Duckdb_cdc_backlog_records)
  peak=$(python3 - "$RUN_DIR/samples.csv" "$peak_col" <<'PY' 2>/dev/null || echo 0
import csv, sys
peak = 0
with open(sys.argv[1], newline='', encoding='utf-8') as handle:
    for row in csv.DictReader(handle):
        try:
            peak = max(peak, int(float(row.get(sys.argv[2]) or 0)))
        except ValueError:
            pass
print(peak)
PY
  )
  bench_meta_set backlog_first "${backlog_first:-0}"
  bench_meta_set backlog_last "${backlog_last:-0}"
  bench_meta_set backlog_peak "${peak:-0}"
  bench_stop_sampler
  local growth_tps budget buffered_now
  growth_tps=$(( (${backlog_last:-0} - ${backlog_first:-0}) / (DURATION > 0 ? DURATION : 1) ))
  buffered_now=$(bench_cdc_buffered_optional 2>/dev/null || echo 0)
  bench_meta_set backlog_growth_tps "$growth_tps"
  bench_meta_set buffered_end "${buffered_now:-0}"
  # A steady run holds only when the backlog is effectively flat: a growth of
  # even a few percent per second accumulates without bound over a long window, so
  # the tolerance is 1 % of the rate (at least 25 tx/s) and the end-of-window
  # backlog must stay small (a tenth of one second at the set rate, at least 1000).
  budget=$(( STEADY_RATE / 100 ))
  [ "$budget" -lt 25 ] && budget=25
  end_budget=$(( STEADY_RATE / 10 ))
  [ "$end_budget" -lt 1000 ] && end_budget=1000
  bench_meta_set steady_growth_budget "$budget"
  bench_meta_set steady_end_budget "$end_budget"
  if [ "$growth_tps" -gt "$budget" ] || [ "${backlog_last:-0}" -gt "$end_budget" ] || [ "${buffered_now:-0}" -gt 0 ]; then
    bench_warn 'the backlog grew during the steady window: the source rate is above what the replica applies at the set reader limit'
    bench_meta_set steady_flat 0
    bench_partial 'the backlog grew during the steady window'
  else
    bench_meta_set steady_flat 1
  fi
  bench_cdc_check_state
  bench_cdc_set duckdb_cdc_reader_max_tps 0
}

run_paced() {
  local sampler_seconds applied_before applied_after backlog delta pace_now
  sampler_seconds=$((FILL_SECONDS + DRAIN_TIMEOUT + 180))
  bench_start_sampler "$sampler_seconds" 1
  applied_before=$(bench_cdc_applied)
  # Pace the reader for the whole fill: while apply_hold=ON the reader keeps
  # moving binlog into the spool, so the pace must be in force before the
  # backlog grows, otherwise the release drains an already-spooled backlog and
  # the run silently measures a plain drain.
  bench_meta_set pace_before_fill 1
  fill_backlog "$PACE"
  pace_now=$(bench_cdc_setting duckdb_cdc_reader_max_tps 2>/dev/null || echo unknown)
  bench_meta_set pace_in_force_after_fill "$pace_now"
  if [ "$pace_now" != "$PACE" ]; then
    bench_warn "the reader pace is $pace_now after the fill, expected $PACE"
    bench_partial 'the reader pace was not in force during the fill'
  fi
  applied_after=$(bench_cdc_applied)
  delta=$((applied_after - applied_before))
  bench_meta_set fill_applied_delta "$delta"
  if [ "$delta" -gt 0 ]; then
    bench_warn 'apply moved during the fill: duckdb_cdc_apply_hold=ON did not freeze the apply path'
    bench_meta_set hold_effective 0
    bench_partial 'duckdb_cdc_apply_hold did not freeze the apply path'
  else
    bench_meta_set hold_effective 1
  fi
  backlog=$(bench_cdc_backlog)
  bench_meta_set backlog_at_release "$backlog"
  if [ "$backlog" -eq 0 ]; then
    bench_warn 'no backlog was accumulated during the fill; the paced window will be empty'
    bench_partial 'no backlog was accumulated during the fill'
  fi
  # The reader is paced before the hold is released, and the pace is also set
  # before the fill: with apply_hold=ON the reader keeps draining the binlog
  # into the spool, so a pace applied only at release time has nothing left to
  # throttle and the window measures a plain drain.
  bench_cdc_set duckdb_cdc_reader_max_tps "$PACE"
  bench_cdc_release_hold
  if bench_wait_backlog_zero "$DRAIN_TIMEOUT"; then
    bench_event cleared
    bench_meta_set cleared 1
  else
    bench_meta_set cleared 0
    bench_warn 'the paced replay did not clear before --drain-timeout; the achieved rate is still reported'
    bench_partial 'the paced replay did not clear before --drain-timeout'
  fi
  bench_stop_sampler
}

run_one() { # scenario run_index label_dir
  local scenario=$1 run_index=$2 label_dir=$3
  RUN_INDEX=$run_index
  RUN_DIR="$label_dir/run-$run_index"
  BENCH_RUN_DIR=$RUN_DIR
  BENCH_RUN_STATUS=ok
  BENCH_PARTIAL_REASONS=()
  mkdir -p "$RUN_DIR"
  : >"$RUN_DIR/meta.env"
  bench_event_reset
  bench_meta_set label "$BASE_LABEL"
  bench_meta_set scenario "$scenario"
  bench_meta_set run "$run_index"
  # The --set overrides are part of the measurement: without them in meta.json a
  # reader cannot tell a baseline run from a run with a plugin toggle enabled.
  if [ ${#SET_OVERRIDES[@]} -gt 0 ]; then
    local joined='' item
    for item in "${SET_OVERRIDES[@]}"; do
      joined="${joined:+$joined }$item"
    done
    bench_meta_set set_overrides "$joined"
  fi
  bench_meta_set started_at "$(bench_iso_utc)"
  bench_meta_set bench_harness "bench/run_cdc_apply.sh"
  bench_meta_set rate "$RATE"
  bench_meta_set duration "$DURATION"
  bench_meta_set warmup "$WARMUP"
  bench_meta_set threads "$THREADS"
  bench_meta_set tables "$TABLES"
  bench_meta_set table_size_requested "$TABLE_SIZE"
  bench_meta_fixture_facts
  # The name actually measured is the fact the metric fallbacks exist for:
  # without it one cannot tell from the artifacts whether backlog_records or
  # pending_records was read.
  bench_meta_set cdc_backlog_var "${BENCH_CDC_BACKLOG_NAME:-unknown}"
  bench_meta_set cdc_source_var "${BENCH_CDC_SRC_NAME:-unknown}"
  bench_check_fixture_size "$TABLE_SIZE"
  bench_meta_set fill_seconds "$FILL_SECONDS"
  bench_meta_set fill_rate "$FILL_RATE"
  bench_meta_set pace "$PACE"
  bench_meta_set settle_timeout "$SETTLE_TIMEOUT"
  bench_meta_set workload "$LIVE_WORKLOAD"
  bench_meta_set fill_workload "$FILL_WORKLOAD"
  bench_meta_set cdc_enabled_before "${BENCH_CDC_ENABLED_BEFORE:-unknown}"
  bench_meta_set cdc_enabled_by_harness "$BENCH_CDC_ENABLED_BY_US"
  bench_record_versions
  if bench_container_running "$BENCH_CLIENT_CONTAINER"; then
    bench_meta_set clock_offset_s "$(bench_clock_offset)"
  fi
  bench_remote_deploy "$BASE_LABEL-$scenario-$run_index-$$"
  bench_log "run $scenario/$run_index -> $RUN_DIR"
  bench_event prepare_start
  prepare_run
  bench_event prepare_done
  case $scenario in
    live) run_live ;;
    drain) run_drain ;;
    paced) run_paced ;;
    steady) run_steady ;;
  esac
  bench_event collect_start
  record_status "$RUN_DIR/status-end.txt"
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

bench_restore_set_overrides() {
  [ ${#SET_OVERRIDE_NAMES[@]} -gt 0 ] || return 0
  [ "${BENCH_KEEP_HOLD:-0}" = 1 ] && return 0
  local i
  for i in "${!SET_OVERRIDE_NAMES[@]}"; do
    bench_cdc_set "${SET_OVERRIDE_NAMES[$i]}" "${SET_OVERRIDE_OLD[$i]}" 2>/dev/null \
      || bench_warn "could not restore ${SET_OVERRIDE_NAMES[$i]}=${SET_OVERRIDE_OLD[$i]}"
  done
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  bench_stop_sampler || true
  bench_cleanup_sysbench || true
  bench_cdc_restore || true
  if [ -n "${BENCH_RUN_DIR:-}" ] && [ -d "$BENCH_RUN_DIR" ]; then
    bench_meta_set finished_at "$(bench_iso_utc)"
    bench_meta_set status "$(bench_status_from_rc "$rc")"
    bench_meta_flush || true
  fi
  bench_restore_set_overrides || true
  bench_remote_cleanup || true
  bench_lock_release || true
  exit "$rc"
}

BENCH_LABEL=$LABEL
bench_set_command "${BENCH_ORIGINAL_ARGS[@]+"${BENCH_ORIGINAL_ARGS[@]}"}"
bench_lock_acquire "$BENCH_FORCE_LOCK"
trap cleanup EXIT INT TERM
bench_prepare_base_dir "$BASE_DIR"
preflight

# --set NAME=VALUE: a plugin toggle applies to every run of this label. The
# previous value is captured so the stand goes back to its old state on exit,
# and the override is recorded in every meta.json through BENCH_SET_OVERRIDES.
if [ ${#SET_OVERRIDES[@]} -gt 0 ]; then
  BENCH_SET_OVERRIDES=''
  for override in "${SET_OVERRIDES[@]}"; do
    name=${override%%=*}; value=${override#*=}
    [ "$name" != "$override" ] || bench_die "--set needs NAME=VALUE, got '$override'"
    old=$(bench_cdc_setting "$name" 2>/dev/null || true)
    [ -n "$old" ] || bench_die "--set: the replica does not expose '$name'"
    if [ "${old^^}" = "${value^^}" ]; then
      BENCH_SET_OVERRIDES+="${name}=${value}(already) "
      bench_log "--set $name=$value: the replica already runs with it"
      continue
    fi
    bench_cdc_set "$name" "$value" || bench_die "--set: the replica did not take $name=$value (read-only options go into the plugin cnf)"
    SET_OVERRIDE_NAMES+=("$name"); SET_OVERRIDE_OLD+=("$old")
    BENCH_SET_OVERRIDES+="${name}=${value}(was ${old}) "
    bench_log "--set $name=$value (was $old)"
  done
  export BENCH_SET_OVERRIDES
fi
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
  if ! python3 "$BENCH_DIR/summarize.py" "$LABEL_DIR" --quiet; then
    bench_warn 'summarize.py failed for this label'
    FINAL_RC=3
  fi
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

bench_log "done: $BASE_DIR (exit $FINAL_RC)"
exit "$FINAL_RC"
