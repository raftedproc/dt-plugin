#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: spill_series.sh SHAPE WORKSPACE load
       spill_series.sh SHAPE WORKSPACE block VARIANT BLOCK

A/B series on the cap of DuckDB temporary files under TPC-C writes to the
source and CH-benCHmark queries on the replica.

load   loads WAREHOUSES TPC-C warehouses and the three CH-benCHmark tables into
       the CDC database of the source without writing them to the binlog,
       creates the same tables with ENGINE=DuckDB on the replica and copies
       the rows. A complete load (equal row counts, WAREHOUSES warehouses,
       history with its key on both sides) is kept; anything else is dropped
       on both sides and loaded again. Fails when the binlog moved during the
       load or when the counts differ afterwards.
block  restarts the replica, sets duckdb_max_temp_directory_size (variant A:
       left at its default 0; variant B: CAP_BYTES), switches CDC on, waits
       for the catch-up and runs RUNS runs. A run: WARMUP_S seconds of TPC-C
       only, catch-up, MEASURE_S seconds of TPC-C with AP_THREADS query
       streams on the replica (the measured window), catch-up, leftover
       queries killed (DuckDB keeps its temporary files allocated after the
       queries end, so their size after the run is recorded, not awaited).
       When the CDC applier stops with an error (the cap is shared with the
       applier's own DuckDB work), the run is recorded with cdc_error and
       the replica is restarted with the same cap before the next run.
       A sampler on the replica records the Duckdb_cdc_*
       counters, the size of the DuckDB temporary directory and the DuckDB
       file size every INTERVAL_S seconds and takes a gdb stack snapshot of
       all threads when Duckdb_cdc_applied has not moved for
       SNAPSHOT_STILL_S seconds while records wait to be applied (at most
       SNAPSHOT_MAX per run, SNAPSHOT_GAP_S apart). Each run leaves
       OUT/spill_<VARIANT>_b<BLOCK>_r<RUN>.json and its raw files in
       OUT/spill-<VARIANT>-b<BLOCK>-r<RUN>/.

Environment (defaults in brackets):
  OUT [required]  STAND_CMD [stand.sh next to this script]
  WAREHOUSES [100]  LOAD_THREADS [16]  COPY_PARALLEL [12]  Q15_VIEW [0: Q15 fails on the replica as in the old series]
  RUNS [2]  TP_THREADS [64]  AP_THREADS [4]  WARMUP_S [60]  MEASURE_S [300]
  INTERVAL_S [5]  STALL_S [60]  SNAPSHOT_STILL_S [20]  SNAPSHOT_MAX [2]  SNAPSHOT_GAP_S [120]
  CAP_BYTES [6442450944]  CATCHUP_TIMEOUT_S [1800]  QUIET_TIMEOUT_S [300]  RESTART_TIMEOUT_S [900]
  LOAD_TIMEOUT_S [10800]  REPLICA_RESTART_CMD [ssh replica: systemctl restart mariadb]
  SPILL_NODE_ROOT [/srv/cdc-bench/spill]  SPILL_CNF_DIR [/srv/cdc-bench/bench]  BENCH_DATABASE [cdc_bench]
  AP_USER [app: the user of the query streams, whose leftover queries are killed after a run]

Exit code: 0; 3 when a run finished but its measurement is incomplete (the
JSON carries "error"); 1 on a timeout, a failed driver, a CDC error outside
a run or a replica that does not recover after a CDC error in a run.
EOF
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
[ $# -ge 3 ] || { usage >&2; exit 2; }
SHAPE=$1
WS=$2
ACTION=$3
shift 3
OUT=${OUT:?OUT is required}
DB=${BENCH_DATABASE:-cdc_bench}
WAREHOUSES=${WAREHOUSES:-100}
LOAD_THREADS=${LOAD_THREADS:-16}
COPY_PARALLEL=${COPY_PARALLEL:-12}
Q15_VIEW=${Q15_VIEW:-0}
RUNS=${RUNS:-2}
TP_THREADS=${TP_THREADS:-64}
AP_THREADS=${AP_THREADS:-4}
WARMUP_S=${WARMUP_S:-60}
MEASURE_S=${MEASURE_S:-300}
INTERVAL_S=${INTERVAL_S:-5}
STALL_S=${STALL_S:-60}
SNAPSHOT_STILL_S=${SNAPSHOT_STILL_S:-20}
SNAPSHOT_MAX=${SNAPSHOT_MAX:-2}
SNAPSHOT_GAP_S=${SNAPSHOT_GAP_S:-120}
CAP_BYTES=${CAP_BYTES:-6442450944}
CATCHUP_TIMEOUT_S=${CATCHUP_TIMEOUT_S:-1800}
QUIET_TIMEOUT_S=${QUIET_TIMEOUT_S:-300}
RESTART_TIMEOUT_S=${RESTART_TIMEOUT_S:-900}
LOAD_TIMEOUT_S=${LOAD_TIMEOUT_S:-10800}
POLL_S=${POLL_S:-5}
REPLICA_RESTART_CMD=${REPLICA_RESTART_CMD:-}
AP_USER=${AP_USER:-app}
NODE_ROOT=${SPILL_NODE_ROOT:-/srv/cdc-bench/spill}
CNF_DIR=${SPILL_CNF_DIR:-/srv/cdc-bench/bench}

for v in $WAREHOUSES $LOAD_THREADS $COPY_PARALLEL $RUNS $TP_THREADS $AP_THREADS $WARMUP_S $MEASURE_S $INTERVAL_S $STALL_S \
  $SNAPSHOT_STILL_S $SNAPSHOT_MAX $SNAPSHOT_GAP_S $CAP_BYTES $CATCHUP_TIMEOUT_S $QUIET_TIMEOUT_S $RESTART_TIMEOUT_S $LOAD_TIMEOUT_S $POLL_S; do
  case $v in '' | *[!0-9]*) echo "not a number: '$v'" >&2; exit 2 ;; esac
done
case $NODE_ROOT$CNF_DIR$DB$AP_USER in *[!A-Za-z0-9/_.-]*) echo "SPILL_NODE_ROOT, SPILL_CNF_DIR, BENCH_DATABASE and AP_USER must be plain paths and names" >&2; exit 2 ;; esac

mkdir -p "$OUT"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$OUT/events.log" >&2; }
node() { "$STAND" "$SHAPE" "$WS" ssh "$@"; }
node_script() {
  local role=$1 f rc
  f=$(mktemp)
  cat > "$f"
  "$STAND" "$SHAPE" "$WS" script "$role" "$f" && rc=0 || rc=$?
  rm -f "$f"
  return "$rc"
}
replica_sql() {
  printf "sudo -n mariadb -NB <<'SPILL_SQL'\n%s\nSPILL_SQL\n" "$1" | node_script replica
}
driver() { node client "SPILL_CNF_DIR=$CNF_DIR SPILL_DB=$DB bash $NODE_ROOT/driver.sh $*"; }
field() { printf '%s\n' "$1" | awk -F'\t' -v k="$2" '$1==k{print $2; exit}'; }

install_file() {
  local role=$1 src=$2 dest=$3
  {
    printf 'set -e\nsudo -n mkdir -p %s\nsudo -n chmod 0777 %s\n' "$NODE_ROOT" "$NODE_ROOT"
    printf "sudo -n tee %s > /dev/null <<'SPILL_FILE_END'\n" "$dest"
    cat "$src"
    printf 'SPILL_FILE_END\n'
  } | node_script "$role"
}

install_tools() {
  install_file client "$here/spill_driver.sh" "$NODE_ROOT/driver.sh"
  install_file replica "$here/spill_sampler.py" "$NODE_ROOT/sampler.py"
  local out
  out=$(driver check) || { log "FAIL: the client cannot reach the source and the replica with the bench credentials"; return 1; }
  printf '%s\n' "$out" > "$OUT/check.txt"
  grep -qx 'gotpc=1.0.12' "$OUT/check.txt" || { log "FAIL: go-tpc 1.0.12 is not installed on the client (run the bench action tpcc_tools): $(tr '\n' ' ' < "$OUT/check.txt")"; return 1; }
  node replica "command -v gdb >/dev/null && command -v python3 >/dev/null" || { log "FAIL: gdb or python3 is missing on the replica (run the bench action tpcc_tools)"; return 1; }
}

replica_status() { replica_sql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"; }

CATCHUP_S=0
CDC_ERROR_MSG=""
wait_caught_up() {
  local limit=$1 t0 st s b p a r prev=""
  t0=$(date +%s)
  while :; do
    st=$(replica_status 2>/dev/null) || st=""
    s=$(field "$st" Duckdb_cdc_state)
    b=$(field "$st" Duckdb_cdc_backlog_records)
    p=$(field "$st" Duckdb_cdc_pending_records)
    a=$(field "$st" Duckdb_cdc_applied)
    r=$(field "$st" Duckdb_cdc_received)
    if [ "$s" = ERROR ]; then
      CDC_ERROR_MSG=$(field "$st" Duckdb_cdc_error)
      log "CDC state ERROR on the replica: $CDC_ERROR_MSG"
      return 2
    fi
    if [ "$s" = RUNNING ] && [ "$b" = 0 ] && [ "$p" = 0 ] && [ -n "$a" ] && [ "$a" = "$r" ]; then
      if [ "$prev" = "$a" ]; then
        CATCHUP_S=$(( $(date +%s) - t0 ))
        return 0
      fi
      prev=$a
    else
      prev=""
    fi
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then
      log "FAIL: no catch-up after ${limit}s: state=${s:-?} backlog=${b:-?} pending=${p:-?} applied=${a:-?} received=${r:-?}"
      return 1
    fi
    sleep "$POLL_S"
  done
}

wait_state() {
  local want=$1 limit=$2 t0 s
  t0=$(date +%s)
  while :; do
    s=$(field "$(replica_status 2>/dev/null || true)" Duckdb_cdc_state)
    [ "$s" = "$want" ] && return 0
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then log "FAIL: CDC state ${s:-unknown}, waited ${limit}s for $want"; return 1; fi
    sleep "$POLL_S"
  done
}

wait_driver() {
  local dir=$1 name=$2 limit=$3 t0 rc
  t0=$(date +%s)
  while :; do
    rc=$(node client "cat $dir/$name.rc 2>/dev/null || true" 2>/dev/null || true)
    if [ -n "$rc" ]; then
      [ "$rc" = 0 ] && return 0
      log "FAIL: driver step $name ended with rc=$rc, last lines: $(node client "tail -5 $dir/$name.log" 2>/dev/null | tr '\n' ' ')"
      return 1
    fi
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then
      log "FAIL: driver step $name did not end within ${limit}s"
      node client "kill \$(cat $dir/$name.pid) 2>/dev/null; pkill -x go-tpc; true" || true
      return 1
    fi
    sleep "$POLL_S"
  done
}

load_complete() {
  local counts=$1
  printf '%s\n' "$counts" | awk -v w="$WAREHOUSES" '
    $1 == "h_pk" { pk = ($2 == 1 && $3 == 1); next }
    { n++; if ($2 == "missing" || $3 == "missing" || $2 != $3 || $2 == 0) bad = 1 }
    $1 == "warehouse" && $2 != w { bad = 1 }
    END { exit !(n == 12 && pk && !bad) }'
}

stop_driver() {
  node client "pkill -x go-tpc; pkill -x mariadb-dump; true" > /dev/null 2>&1 || true
  node replica "sudo -n bash -c 'p=\$(cat $NODE_ROOT/sampler.pid 2>/dev/null) && kill \$p 2>/dev/null; true'" > /dev/null 2>&1 || true
}

do_load() {
  local dir=$NODE_ROOT/load before after counts
  install_tools
  wait_caught_up "$CATCHUP_TIMEOUT_S" || return 1
  counts=$(driver counts)
  printf '%s\n' "$counts" > "$OUT/counts_before.txt"
  if load_complete "$counts"; then
    log "TPC-C with $WAREHOUSES warehouses is already loaded on both sides, nothing to do"
    cp "$OUT/counts_before.txt" "$OUT/counts.txt"
    return 0
  fi
  node client "rm -rf $dir && mkdir -p $dir"
  before=$(driver binlog)
  log "loading $WAREHOUSES warehouses with $LOAD_THREADS threads; source binlog at $before"
  driver drop
  driver bg "$dir" prepare prepare "$WAREHOUSES" "$LOAD_THREADS"
  wait_driver "$dir" prepare "$LOAD_TIMEOUT_S" || return 1
  after=$(driver binlog)
  [ "$after" = "$before" ] || { log "FAIL: the source binlog moved during the TPC-C prepare ($before -> $after): the rows reached the binlog and the stream may stop"; return 1; }
  log "creating the DuckDB tables on the replica"
  driver ddl >> "$OUT/events.log"
  log "copying the rows to the replica, $COPY_PARALLEL tables at a time"
  driver bg "$dir" copy copy "$dir" "$COPY_PARALLEL"
  wait_driver "$dir" copy "$LOAD_TIMEOUT_S" || return 1
  node client "cat $dir/copy_*.log" > "$OUT/copy.txt" || true
  if [ "$Q15_VIEW" = 1 ]; then driver view; fi
  after=$(driver binlog)
  [ "$after" = "$before" ] || { log "FAIL: the source binlog moved during the load ($before -> $after)"; return 1; }
  wait_caught_up "$CATCHUP_TIMEOUT_S" || return 1
  counts=$(driver counts)
  printf '%s\n' "$counts" > "$OUT/counts.txt"
  load_complete "$counts" || { log "FAIL: row counts differ between source and replica after the load: $(tr '\n' ' ' < "$OUT/counts.txt")"; return 1; }
  log "load done: $(tr '\n' ' ' < "$OUT/counts.txt")"
}

restart_replica() {
  local cap=$1 t0 got
  log "restarting the replica for variant $VARIANT (temporary file cap $cap)"
  replica_sql "SET GLOBAL duckdb_cdc_enabled=OFF" > /dev/null
  wait_state STOPPED 300 || return 1
  if [ -n "$REPLICA_RESTART_CMD" ]; then
    bash -c "$REPLICA_RESTART_CMD"
  else
    node replica "sudo -n systemctl restart mariadb"
  fi
  t0=$(date +%s)
  until replica_sql "SELECT 1" > /dev/null 2>&1; do
    if [ $(( $(date +%s) - t0 )) -ge "$RESTART_TIMEOUT_S" ]; then log "FAIL: the replica did not answer ${RESTART_TIMEOUT_S}s after the restart"; return 1; fi
    sleep "$POLL_S"
  done
  if [ "$cap" != 0 ]; then replica_sql "SET GLOBAL duckdb_max_temp_directory_size=$cap" > /dev/null; fi
  SETTINGS=$(replica_sql "SELECT @@global.duckdb_max_temp_directory_size, @@global.duckdb_memory_limit, @@global.duckdb_max_threads, IFNULL(@@global.duckdb_temp_directory, ''), @@datadir")
  got=$(printf '%s\n' "$SETTINGS" | cut -f1)
  [ "$got" = "$cap" ] || { log "FAIL: duckdb_max_temp_directory_size is '$got' after the restart, expected $cap"; return 1; }
  TMPDIR_NODE=$(printf '%s\n' "$SETTINGS" | cut -f4)
  DATADIR_NODE=$(printf '%s\n' "$SETTINGS" | cut -f5)
  [ -n "$TMPDIR_NODE" ] || TMPDIR_NODE=${DATADIR_NODE%/}/duckdb_tmp
  replica_sql "SET GLOBAL duckdb_cdc_enabled=ON" > /dev/null
  wait_caught_up "$CATCHUP_TIMEOUT_S" || return 1
  log "replica ready after ${CATCHUP_S}s: $(printf '%s' "$SETTINGS" | tr '\t' ' ')"
}

quiesce_replica() {
  {
    printf 'user=%s\n' "$AP_USER"
    cat <<'EOF_QUIESCE'
ids=$(sudo -n mariadb -NBe "select id from information_schema.processlist where user='$user' and command='Query'")
n=0
for id in $ids; do sudo -n mariadb -e "KILL QUERY $id" 2>/dev/null && n=$((n + 1)); done
echo "$n"
EOF_QUIESCE
  } | node_script replica
}

ap_queries() { replica_sql "select count(*) from information_schema.processlist where user='$AP_USER' and command='Query'" 2>/dev/null || echo unknown; }
tmp_kb() { node replica "sudo -n du -sk $TMPDIR_NODE 2>/dev/null | cut -f1 || echo 0"; }

RUN_RC=0
CAP=0
run_one() {
  local run=$1 label dir out_l rc=0 pre warm_c=0 catch=0 killed=0 tmp_after=0 t0 order cdc_phase="" w
  label=spill-$VARIANT-b$BLOCK-r$run
  dir=$NODE_ROOT/$label
  out_l=$OUT/$label
  order=$(( (BLOCK - 1) * RUNS + run ))
  rm -rf "$out_l"
  mkdir -p "$out_l"
  w=0
  wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
  if [ "$w" -eq 2 ]; then
    log "WARNING: the CDC applier is in ERROR before run $label; restarting the replica"
    restart_replica "$CAP" || return 1
  elif [ "$w" -ne 0 ]; then
    return 1
  fi
  pre=$CATCHUP_S
  stop_driver
  node client "rm -rf $dir && mkdir -p $dir"
  node replica "sudo -n rm -rf $dir && sudo -n mkdir -p $dir"
  node replica "sudo -n bash -c 'setsid nohup python3 $NODE_ROOT/sampler.py $dir $INTERVAL_S $SNAPSHOT_STILL_S $SNAPSHOT_MAX $SNAPSHOT_GAP_S $(( WARMUP_S + MEASURE_S + 2 * CATCHUP_TIMEOUT_S + QUIET_TIMEOUT_S + 600 )) $TMPDIR_NODE $DATADIR_NODE > $dir/sampler.out 2>&1 < /dev/null & echo \$! > $NODE_ROOT/sampler.pid'"
  log "run $label: warmup ${WARMUP_S}s with $TP_THREADS TPC-C threads"
  driver bg "$dir" warm warm "$dir" "$WAREHOUSES" "$WARMUP_S" "$TP_THREADS"
  wait_driver "$dir" warm $(( WARMUP_S + 300 )) || rc=1
  if [ "$rc" -eq 0 ]; then
    w=0
    wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
    case $w in 0) warm_c=$CATCHUP_S ;; 2) cdc_phase=warmup ;; *) rc=1 ;; esac
  fi
  if [ "$rc" -eq 0 ] && [ -z "$cdc_phase" ]; then
    log "run $label: measured window ${MEASURE_S}s, $TP_THREADS TPC-C threads and $AP_THREADS query streams on the replica"
    driver bg "$dir" ch ch "$dir" "$WAREHOUSES" "$MEASURE_S" "$TP_THREADS" "$AP_THREADS"
    wait_driver "$dir" ch $(( MEASURE_S + 600 )) || rc=1
  fi
  if [ "$rc" -eq 0 ] && [ -z "$cdc_phase" ]; then
    w=0
    wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
    case $w in 0) catch=$CATCHUP_S ;; 2) cdc_phase=window ;; *) rc=1 ;; esac
  fi
  killed=$(quiesce_replica 2>/dev/null || echo 0)
  t0=$(date +%s)
  while [ "$(ap_queries)" != 0 ]; do
    if [ $(( $(date +%s) - t0 )) -ge "$QUIET_TIMEOUT_S" ]; then log "WARNING: queries of $AP_USER still run on the replica ${QUIET_TIMEOUT_S}s after the run"; break; fi
    sleep "$POLL_S"
  done
  tmp_after=$(tmp_kb)
  node replica "sudo -n touch $dir/stop"
  t0=$(date +%s)
  until node replica "sudo -n grep -q ' stop\$' $dir/sampler.log" 2>/dev/null; do
    if [ $(( $(date +%s) - t0 )) -ge 180 ]; then log "WARNING: the sampler of $label did not stop on its own"; break; fi
    sleep "$POLL_S"
  done
  stop_driver
  mkdir -p "$out_l/replica" "$out_l/client"
  node replica "sudo -n tar czf - -C $NODE_ROOT $label" | tar xzf - -C "$out_l/replica" || log "WARNING: could not fetch the replica files of $label"
  node client "tar czf - -C $NODE_ROOT $label" | tar xzf - -C "$out_l/client" || log "WARNING: could not fetch the client files of $label"
  python3 -I - "$out_l/context.json" "$( [ -n "$cdc_phase" ] && printf '%s' "$CDC_ERROR_MSG")" <<PY
import json, sys
settings = """$SETTINGS""".strip().split("\t")
json.dump({
    "label": "$label", "variant": "$VARIANT", "block": $BLOCK, "run": $run, "order": $order,
    "cap_bytes": $( [ "$VARIANT" = B ] && echo "$CAP_BYTES" || echo 0 ),
    "settings": dict(zip(["max_temp_directory_size", "memory_limit", "max_threads", "temp_directory", "datadir"], settings)),
    "warehouses": $WAREHOUSES, "tp_threads": $TP_THREADS, "ap_threads": $AP_THREADS,
    "warmup_s": $WARMUP_S, "measure_s": $MEASURE_S, "interval_s": $INTERVAL_S, "stall_s": $STALL_S,
    "snapshot_still_s": $SNAPSHOT_STILL_S, "pre_catchup_s": $pre, "warm_catchup_s": $warm_c,
    "catchup_s": $catch, "catchup_ok": $( [ "$rc" -eq 0 ] && [ -z "$cdc_phase" ] && echo True || echo False ),
    "killed_queries": int("${killed:-0}" or 0), "tmp_after_kb": int("${tmp_after:-0}" or 0),
    "cdc_error": $( [ -n "$cdc_phase" ] && echo True || echo False ), "cdc_error_phase": "$cdc_phase",
    "cdc_error_message": sys.argv[2],
}, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  python3 -I "$here/spill_run.py" --dir "$out_l" --label "$label" --out "$OUT/spill_${VARIANT}_b${BLOCK}_r${run}.json" || RUN_RC=3
  [ "$rc" -eq 0 ] || return 1
  if [ -n "$cdc_phase" ]; then
    log "WARNING: run $label: the CDC applier stopped with an error during the $cdc_phase; recorded as an outcome, restarting the replica to recover"
    restart_replica "$CAP" || return 1
  fi
  log "run $label done: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("cdc_error=%s stall=%s longest_still_s=%s age_mean=%s peak_tmp_gib=%s applied_tps=%s tpmC=%s queries=%s errors=%s max_temp=%s" % tuple(d.get(k) for k in ("cdc_error","stall","longest_still_s","data_age_mean_s","peak_tmp_gib","applied_tps","tpmc","queries","query_errors","query_errors_max_temp")))' "$OUT/spill_${VARIANT}_b${BLOCK}_r${run}.json" 2>/dev/null || echo 'no result')"
}

do_block() {
  local cap counts r w
  case $VARIANT in A) cap=0 ;; B) cap=$CAP_BYTES ;; *) echo "variant must be A or B" >&2; exit 2 ;; esac
  case $BLOCK in '' | *[!0-9]* | 0) echo "block must be a positive number" >&2; exit 2 ;; esac
  install_tools
  w=0
  wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
  if [ "$w" -eq 2 ]; then
    log "the CDC applier is in ERROR before block $BLOCK; the restart of the block clears it"
  elif [ "$w" -ne 0 ]; then
    return 1
  fi
  CAP=$cap
  restart_replica "$cap" || return 1
  counts=$(driver counts)
  load_complete "$counts" || { log "FAIL: TPC-C is not loaded on both sides (run the load action): $(printf '%s' "$counts" | tr '\n' ' ')"; return 1; }
  for r in $(seq 1 "$RUNS"); do
    run_one "$r" || return 1
  done
  return "$RUN_RC"
}

trap stop_driver EXIT
case $ACTION in
  load) do_load ;;
  block)
    VARIANT=${1:-}
    BLOCK=${2:-}
    do_block
    ;;
  *) usage >&2; exit 2 ;;
esac
