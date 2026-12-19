#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: spill_series.sh SHAPE WORKSPACE load
       spill_series.sh SHAPE WORKSPACE block VARIANT BLOCK
       spill_series.sh SHAPE WORKSPACE standid
       spill_series.sh SHAPE WORKSPACE worst load|block

A/B series on the cap of DuckDB temporary files under TPC-C writes to the
source and CH-benCHmark queries on the replica.

load    loads WAREHOUSES TPC-C warehouses and the three CH-benCHmark tables
        into the CDC database of the source without writing them to the
        binlog, creates the same tables with ENGINE=DuckDB on the replica and
        copies the rows. A complete load (equal row counts, WAREHOUSES
        warehouses, history with its key on both sides) is kept; anything
        else is dropped on both sides and loaded again. Fails when the binlog
        moved during the load or when the counts differ afterwards. With
        Q15_VIEW=1 the revenue1 view of Q15 is created on the replica too;
        through that view Q15 runs for minutes even on one warehouse and
        holds the end of the window, so CH_QUERIES leaves Q15 out by default.
block   restarts the replica, sets duckdb_max_temp_directory_size (variant A:
        left at its default 0; variant B: CAP_BYTES), switches CDC on, waits
        for the catch-up and runs RUNS runs. A run: WARMUP_S seconds of TPC-C
        only, catch-up, MEASURE_S seconds of TPC-C with AP_THREADS query
        streams on the replica (the measured window), leftover queries
        killed, catch-up. A CDC error, a catch-up that does not finish within
        CATCHUP_TIMEOUT_S and a driver that fails or hangs are recorded as
        outcomes of the run; the replica is then restarted with the same cap
        and the block goes on. After the last run the source binlogs the CDC
        has already received are purged and the disk use of both nodes is
        logged. A sampler on the replica records the Duckdb_cdc_* counters,
        the size of the DuckDB temporary directory and the DuckDB file size
        every INTERVAL_S seconds and, inside the measured window only, takes
        a gdb stack snapshot of all threads when Duckdb_cdc_applied has not
        moved for SNAPSHOT_STILL_S seconds while records wait to be applied
        (at most SNAPSHOT_MAX per run, SNAPSHOT_GAP_S apart). Each run leaves
        OUT/<PREFIX>_<VARIANT>_b<BLOCK>_r<RUN>.json and its raw files in
        OUT/<PREFIX>-<VARIANT>-b<BLOCK>-r<RUN>/.
standid prints the identity of the replica instance; every run JSON carries
        it, so a summary can keep the runs of one stand.
worst   prints the longest time in minutes that load or one block can take
        with the current environment, every wait at its limit.

Environment (defaults in brackets):
  OUT [required]  STAND_CMD [stand.sh next to this script]  SPILL_PREFIX [spill]
  STRICT [0; 1: exit 3 when a run is not a clean run, for a canary]
  WAREHOUSES [100]  LOAD_THREADS [16]  COPY_PARALLEL [12]  Q15_VIEW [0]
  CH_QUERIES [q1..q14,q16..q22: the CH-benCHmark queries of the window]
  RUNS [2]  TP_THREADS [64]  AP_THREADS [4]  WARMUP_S [60]  MEASURE_S [300]
  INTERVAL_S [5]  STALL_S [60]  SNAPSHOT_STILL_S [60]  SNAPSHOT_MAX [2]  SNAPSHOT_GAP_S [120]
  CAP_BYTES [6442450944]  CATCHUP_TIMEOUT_S [600]  QUIET_TIMEOUT_S [120]  RESTART_TIMEOUT_S [600]
  STOP_TIMEOUT_S [120]  LOAD_TIMEOUT_S [5400]  REPLICA_RESTART_CMD [ssh replica: systemctl restart mariadb]
  SPILL_NODE_ROOT [/srv/cdc-bench/spill]  SPILL_CNF_DIR [/srv/cdc-bench/bench]  BENCH_DATABASE [cdc_bench]
  SQL_TIMEOUT_S [60: limit of one remote mariadb call]
The user of the query streams, whose leftover queries are killed after a run,
is read from the replica.cnf that the driver uses.
When OUT lies in a campaign state directory (OUT/../../stand.env with UP_AT)
and CDC_BENCH_MAX_HOURS is set, a run starts only if its worst case ends
25 minutes before the stand's lifetime does; otherwise the block ends with 3.

go-tpc takes the database password only on its command line, so it is
visible in the process list of the client while a driver step runs.

Exit code: 0; 3 when a run finished but its measurement is incomplete (the
JSON carries "error") or, with STRICT=1, when a run is not clean; 1 when the
tools, the load or a replica restart fail.
EOF
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
[ $# -ge 3 ] || { usage >&2; exit 2; }
SHAPE=$1
WS=$2
ACTION=$3
shift 3
DB=${BENCH_DATABASE:-cdc_bench}
WAREHOUSES=${WAREHOUSES:-100}
LOAD_THREADS=${LOAD_THREADS:-16}
COPY_PARALLEL=${COPY_PARALLEL:-12}
Q15_VIEW=${Q15_VIEW:-0}
CH_QUERIES=${CH_QUERIES:-q1,q2,q3,q4,q5,q6,q7,q8,q9,q10,q11,q12,q13,q14,q16,q17,q18,q19,q20,q21,q22}
RUNS=${RUNS:-2}
TP_THREADS=${TP_THREADS:-64}
AP_THREADS=${AP_THREADS:-4}
WARMUP_S=${WARMUP_S:-60}
MEASURE_S=${MEASURE_S:-300}
INTERVAL_S=${INTERVAL_S:-5}
STALL_S=${STALL_S:-60}
SNAPSHOT_STILL_S=${SNAPSHOT_STILL_S:-60}
SNAPSHOT_MAX=${SNAPSHOT_MAX:-2}
SNAPSHOT_GAP_S=${SNAPSHOT_GAP_S:-120}
CAP_BYTES=${CAP_BYTES:-6442450944}
CATCHUP_TIMEOUT_S=${CATCHUP_TIMEOUT_S:-600}
QUIET_TIMEOUT_S=${QUIET_TIMEOUT_S:-120}
RESTART_TIMEOUT_S=${RESTART_TIMEOUT_S:-600}
STOP_TIMEOUT_S=${STOP_TIMEOUT_S:-120}
LOAD_TIMEOUT_S=${LOAD_TIMEOUT_S:-5400}
POLL_S=${POLL_S:-5}
REPLICA_RESTART_CMD=${REPLICA_RESTART_CMD:-}
AP_USER=""
SQL_TIMEOUT_S=${SQL_TIMEOUT_S:-60}
NODE_ROOT=${SPILL_NODE_ROOT:-/srv/cdc-bench/spill}
CNF_DIR=${SPILL_CNF_DIR:-/srv/cdc-bench/bench}
PREFIX=${SPILL_PREFIX:-spill}
STRICT=${STRICT:-0}
SAMPLER_STOP_S=60
FETCH_S=120

for v in $WAREHOUSES $LOAD_THREADS $COPY_PARALLEL $RUNS $TP_THREADS $AP_THREADS $WARMUP_S $MEASURE_S $INTERVAL_S $STALL_S \
  $SNAPSHOT_STILL_S $SNAPSHOT_MAX $SNAPSHOT_GAP_S $CAP_BYTES $CATCHUP_TIMEOUT_S $QUIET_TIMEOUT_S $RESTART_TIMEOUT_S \
  $STOP_TIMEOUT_S $LOAD_TIMEOUT_S $POLL_S $Q15_VIEW $STRICT $SQL_TIMEOUT_S; do
  case $v in '' | *[!0-9]*) echo "not a number: '$v'" >&2; exit 2 ;; esac
done
case $CH_QUERIES in '' | *[!q0-9,]*) echo "CH_QUERIES must be a comma separated list like q1,q2" >&2; exit 2 ;; esac
case $NODE_ROOT$CNF_DIR$DB$PREFIX in *[!A-Za-z0-9/_.-]*) echo "SPILL_NODE_ROOT, SPILL_CNF_DIR, BENCH_DATABASE and SPILL_PREFIX must be plain paths and names" >&2; exit 2 ;; esac

WARM_LIMIT_S=$(( WARMUP_S + 120 ))
CH_LIMIT_S=$(( MEASURE_S + 300 ))
SLACK_S=$(( SQL_TIMEOUT_S + POLL_S ))
QUICK_S=$(( 2 * SQL_TIMEOUT_S ))
COUNTS_S=$(( 10 * SQL_TIMEOUT_S ))
RECOVER_S=$(( STOP_TIMEOUT_S + SLACK_S + RESTART_TIMEOUT_S + RESTART_TIMEOUT_S + SLACK_S + 3 * SQL_TIMEOUT_S + CATCHUP_TIMEOUT_S + SLACK_S ))
WAIT_S=$(( CATCHUP_TIMEOUT_S + SLACK_S ))
RUN_WORST_S=$(( WAIT_S + RECOVER_S + 3 * SQL_TIMEOUT_S + WARM_LIMIT_S + SLACK_S + WAIT_S + CH_LIMIT_S + SLACK_S \
  + QUIET_TIMEOUT_S + 2 * SQL_TIMEOUT_S + SLACK_S + WAIT_S + SAMPLER_STOP_S + SLACK_S + FETCH_S + RECOVER_S ))

worst_minutes() {
  local s run
  case $1 in
    load) s=$(( CATCHUP_TIMEOUT_S + 2 * LOAD_TIMEOUT_S + CATCHUP_TIMEOUT_S + 600 + 2 * COUNTS_S + 5 * QUICK_S )) ;;
    block)
      s=$(( 120 + QUICK_S + 2 * SQL_TIMEOUT_S + RECOVER_S + COUNTS_S + RUNS * RUN_WORST_S + 4 * SQL_TIMEOUT_S + 120 ))
      ;;
    *) echo "worst load|block" >&2; exit 2 ;;
  esac
  echo $(( (s + 59) / 60 ))
}

if [ "$ACTION" = worst ]; then worst_minutes "${1:-}"; exit 0; fi

OUT=${OUT:?OUT is required}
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
  printf "sudo -n timeout %s mariadb -NB <<'SPILL_SQL'\n%s\nSPILL_SQL\n" "$SQL_TIMEOUT_S" "$1" | node_script replica
}
source_sql() {
  printf "sudo -n timeout %s mariadb -NB <<'SPILL_SQL'\n%s\nSPILL_SQL\n" "$SQL_TIMEOUT_S" "$1" | node_script source
}
driver() {
  local limit=$QUICK_S
  [ "$1" = counts ] && limit=$COUNTS_S
  node client "SPILL_CNF_DIR=$CNF_DIR SPILL_DB=$DB timeout $limit bash $NODE_ROOT/driver.sh $*"
}
field() { printf '%s\n' "$1" | awk -F'\t' -v k="$2" '$1==k{print $2; exit}'; }

install_file() {
  local role=$1 src=$2 dest=$3
  {
    printf 'set -e\nroot=%s\n' "$NODE_ROOT"
    cat <<'EOF_OWNER'
sudo -n install -d -m 0755 -o "$(id -un)" -g "$(id -gn)" "$root"
EOF_OWNER
    printf "sudo -n tee %s > /dev/null <<'SPILL_FILE_END'\n" "$dest"
    cat "$src"
    printf 'SPILL_FILE_END\n'
  } | node_script "$role"
}

install_tools() {
  install_file client "$here/spill_driver.sh" "$NODE_ROOT/driver.sh" || { log "FAIL: could not install the driver on the client"; return 1; }
  install_file replica "$here/spill_sampler.py" "$NODE_ROOT/sampler.py" || { log "FAIL: could not install the sampler on the replica"; return 1; }
  local out
  out=$(driver check) || { log "FAIL: the driver check could not run on the client"; return 1; }
  printf '%s\n' "$out" > "$OUT/check.txt"
  grep -qx 'gotpc=missing' "$OUT/check.txt" && { log "FAIL: go-tpc is missing on the client (run the bench action tpcc_tools)"; return 1; }
  grep -qx 'gotpc=1.0.12' "$OUT/check.txt" || { log "FAIL: go-tpc on the client is not 1.0.12 (run the bench action tpcc_tools): $(tr '\n' ' ' < "$OUT/check.txt")"; return 1; }
  { grep -qx 'source=1' "$OUT/check.txt" && grep -qx 'replica=1' "$OUT/check.txt"; } || { log "FAIL: the client cannot reach the source and the replica with the bench credentials: $(tr '\n' ' ' < "$OUT/check.txt")"; return 1; }
  node replica "command -v gdb >/dev/null && command -v python3 >/dev/null" || { log "FAIL: gdb or python3 is missing on the replica (run the bench action tpcc_tools)"; return 1; }
  AP_USER=$(sed -n 's/^apuser=//p' "$OUT/check.txt")
  case $AP_USER in '' | *[!A-Za-z0-9_.-]*) log "FAIL: the driver reports no usable query user in replica.cnf: '$AP_USER'"; return 1 ;; esac
}

replica_status() { replica_sql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"; }

BINLOG_AT=""
received_all() {
  local rf=$1 rp=$2 af=${3:-} out
  BINLOG_AT=""
  case $rf in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac
  case $rp in '' | *[!0-9]*) return 1 ;; esac
  case $af in *[!A-Za-z0-9._-]*) return 1 ;; esac
  out=$({
    printf 'set -o pipefail\nrf=%s\nrp=%s\naf=%s\nlimit=%s\n' "$rf" "$rp" "$af" "$SQL_TIMEOUT_S"
    cat <<'EOF_BINLOG'
m=$(sudo -n timeout "$limit" mariadb -NBe 'SHOW MASTER STATUS') || exit 0
mf=$(printf '%s\n' "$m" | cut -f1)
mp=$(printf '%s\n' "$m" | cut -f2)
echo "at $mf:$mp"
[ -n "$mf" ] && [ -n "$mp" ] && [ "$rf" = "$mf" ] || exit 0
[ -z "$af" ] || [ "$af" = "$mf" ] || exit 0
if [ "$rp" -ge "$mp" ]; then echo received; exit 0; fi
rest=$(sudo -n timeout "$limit" mariadb -NBe "SHOW BINLOG EVENTS IN '$rf' FROM $rp LIMIT 50") || exit 0
[ "$(grep -c . <<< "$rest")" -lt 50 ] || exit 0
types=$(cut -f3 <<< "$rest") || exit 0
rc=0
grep -vxE 'Format_desc|Gtid_list|Binlog_checkpoint|Rotate|Start_encryption|' <<< "$types" > /dev/null || rc=$?
if [ "$rc" -eq 1 ]; then echo received; fi
EOF_BINLOG
  } | node_script source 2>/dev/null) || return 1
  BINLOG_AT=$(printf '%s\n' "$out" | sed -n 's/^at //p')
  grep -qx received <<< "$out"
}

CATCHUP_S=0
CDC_ERROR_MSG=""
LAST_RECEIVED_AT=""
wait_caught_up() {
  local limit=$1 t0 st s b p a r rf rp ok prev=""
  t0=$(date +%s)
  while :; do
    st=$(replica_status 2>/dev/null) || st=""
    s=$(field "$st" Duckdb_cdc_state)
    b=$(field "$st" Duckdb_cdc_backlog_records)
    p=$(field "$st" Duckdb_cdc_pending_records)
    a=$(field "$st" Duckdb_cdc_applied)
    r=$(field "$st" Duckdb_cdc_received)
    rf=$(field "$st" Duckdb_cdc_received_file)
    rp=$(field "$st" Duckdb_cdc_received_position)
    LAST_RECEIVED_AT=${rf:-?}:${rp:-?}
    if [ "$s" = ERROR ]; then
      CDC_ERROR_MSG=$(field "$st" Duckdb_cdc_error)
      log "CDC state ERROR on the replica: $CDC_ERROR_MSG"
      return 2
    fi
    ok=0
    BINLOG_AT=""
    if [ "$s" = RUNNING ] && [ "$b" = 0 ] && [ "$p" = 0 ] && [ -n "$a" ] && [ "$a" = "$r" ] && received_all "$rf" "$rp"; then ok=1; fi
    if [ "$ok" = 1 ]; then
      if [ "$prev" = "$a" ]; then
        CATCHUP_S=$(( $(date +%s) - t0 ))
        return 0
      fi
      prev=$a
    else
      prev=""
    fi
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then
      log "no catch-up after ${limit}s: state=${s:-?} backlog=${b:-?} pending=${p:-?} applied=${a:-?} received=${r:-?} at ${rf:-?}:${rp:-?}, source binlog at ${BINLOG_AT:-?}"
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
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then log "CDC state ${s:-unknown}, waited ${limit}s for $want"; return 1; fi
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
      log "driver step $name ended with rc=$rc, last lines: $(node client "tail -5 $dir/$name.log" 2>/dev/null | tr '\n' ' ')"
      return 1
    fi
    if [ $(( $(date +%s) - t0 )) -ge "$limit" ]; then
      log "driver step $name did not end within ${limit}s"
      node client "kill \$(cat $dir/$name.pid) 2>/dev/null; pkill -x go-tpc; sudo -n pkill -x mariadb-dump; true" || true
      return 2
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
  node client "pkill -x go-tpc; sudo -n pkill -x mariadb-dump; true" > /dev/null 2>&1 || true
  node replica "sudo -n bash -c 'p=\$(cat $NODE_ROOT/sampler.pid 2>/dev/null) && kill \$p 2>/dev/null; true'" > /dev/null 2>&1 || true
}

create_view() {
  if [ "$Q15_VIEW" = 1 ]; then
    driver view || { log "FAIL: could not create the revenue1 view of Q15 on the replica"; return 1; }
    log "the revenue1 view of Q15 is on the replica"
  fi
}

do_load() {
  local dir=$NODE_ROOT/load before after counts
  install_tools || return 1
  wait_caught_up "$CATCHUP_TIMEOUT_S" || { log "FAIL: the replica is not caught up before the load"; return 1; }
  counts=$(driver counts)
  printf '%s\n' "$counts" > "$OUT/counts_before.txt"
  if load_complete "$counts"; then
    log "TPC-C with $WAREHOUSES warehouses is already loaded on both sides, nothing to do"
    cp "$OUT/counts_before.txt" "$OUT/counts.txt"
    create_view
    return
  fi
  node client "rm -rf $dir && mkdir -p $dir" || { log "FAIL: could not prepare $dir on the client"; return 1; }
  before=$(driver binlog)
  log "loading $WAREHOUSES warehouses with $LOAD_THREADS threads; source binlog at $before"
  driver drop || { log "FAIL: could not drop the old TPC-C tables"; return 1; }
  driver bg "$dir" prepare prepare "$WAREHOUSES" "$LOAD_THREADS" || { log "FAIL: could not start the prepare"; return 1; }
  wait_driver "$dir" prepare "$LOAD_TIMEOUT_S" || { log "FAIL: the TPC-C prepare failed"; return 1; }
  after=$(driver binlog)
  [ "$after" = "$before" ] || { log "FAIL: the source binlog moved during the TPC-C prepare ($before -> $after): the rows reached the binlog and the stream may stop"; return 1; }
  log "creating the DuckDB tables on the replica"
  driver ddl >> "$OUT/events.log" || { log "FAIL: could not create the DuckDB tables on the replica"; return 1; }
  log "copying the rows to the replica, $COPY_PARALLEL tables at a time"
  driver bg "$dir" copy copy "$dir" "$COPY_PARALLEL" || { log "FAIL: could not start the copy"; return 1; }
  wait_driver "$dir" copy "$LOAD_TIMEOUT_S" || { log "FAIL: the copy to the replica failed"; return 1; }
  node client "cat $dir/copy_*.log" > "$OUT/copy.txt" || true
  create_view || return 1
  after=$(driver binlog)
  [ "$after" = "$before" ] || { log "FAIL: the source binlog moved during the load ($before -> $after)"; return 1; }
  wait_caught_up "$CATCHUP_TIMEOUT_S" || { log "FAIL: no catch-up after the load"; return 1; }
  counts=$(driver counts)
  printf '%s\n' "$counts" > "$OUT/counts.txt"
  load_complete "$counts" || { log "FAIL: row counts differ between source and replica after the load: $(tr '\n' ' ' < "$OUT/counts.txt")"; return 1; }
  log "load done: $(tr '\n' ' ' < "$OUT/counts.txt")"
}

restart_replica() {
  local cap=$1 t0 got
  log "restarting the replica for variant $VARIANT (temporary file cap $cap)"
  replica_sql "SET GLOBAL duckdb_cdc_enabled=OFF" > /dev/null || { log "FAIL: could not switch CDC off on the replica"; return 1; }
  wait_state STOPPED "$STOP_TIMEOUT_S" || { log "FAIL: CDC did not stop before the restart"; return 1; }
  if [ -n "$REPLICA_RESTART_CMD" ]; then
    bash -c "$REPLICA_RESTART_CMD" || { log "FAIL: the restart command failed"; return 1; }
  else
    node replica "sudo -n timeout $RESTART_TIMEOUT_S systemctl restart mariadb" || { log "FAIL: systemctl restart mariadb failed on the replica or took over ${RESTART_TIMEOUT_S}s"; return 1; }
  fi
  t0=$(date +%s)
  until replica_sql "SELECT 1" > /dev/null 2>&1; do
    if [ $(( $(date +%s) - t0 )) -ge "$RESTART_TIMEOUT_S" ]; then log "FAIL: the replica did not answer ${RESTART_TIMEOUT_S}s after the restart"; return 1; fi
    sleep "$POLL_S"
  done
  if [ "$cap" != 0 ]; then
    replica_sql "SET GLOBAL duckdb_max_temp_directory_size=$cap" > /dev/null || { log "FAIL: could not set duckdb_max_temp_directory_size"; return 1; }
  fi
  SETTINGS=$(replica_sql "SELECT @@global.duckdb_max_temp_directory_size, @@global.duckdb_memory_limit, @@global.duckdb_max_threads, IFNULL(@@global.duckdb_temp_directory, ''), @@datadir") || { log "FAIL: could not read the DuckDB settings"; return 1; }
  got=$(printf '%s\n' "$SETTINGS" | cut -f1)
  [ "$got" = "$cap" ] || { log "FAIL: duckdb_max_temp_directory_size is '$got' after the restart, expected $cap"; return 1; }
  TMPDIR_NODE=$(printf '%s\n' "$SETTINGS" | cut -f4)
  DATADIR_NODE=$(printf '%s\n' "$SETTINGS" | cut -f5)
  [ -n "$TMPDIR_NODE" ] || TMPDIR_NODE=${DATADIR_NODE%/}/duckdb_tmp
  replica_sql "SET GLOBAL duckdb_cdc_enabled=ON" > /dev/null || { log "FAIL: could not switch CDC on after the restart"; return 1; }
  wait_caught_up "$CATCHUP_TIMEOUT_S" || { log "FAIL: no catch-up after the restart"; return 1; }
  log "replica ready after ${CATCHUP_S}s: $(printf '%s' "$SETTINGS" | tr '\t' ' ')"
}

quiesce_replica() {
  {
    printf 'user=%s\nlimit=%s\n' "$AP_USER" "$SQL_TIMEOUT_S"
    cat <<'EOF_QUIESCE'
ids=$(sudo -n timeout "$limit" mariadb -NBe "select id from information_schema.processlist where user='$user' and command='Query'")
n=0
for id in $ids; do sudo -n timeout "$limit" mariadb -e "KILL QUERY $id" 2>/dev/null && n=$((n + 1)); done
echo "$n"
EOF_QUIESCE
  } | node_script replica
}

ap_queries() { replica_sql "select count(*) from information_schema.processlist where user='$AP_USER' and command='Query'" 2>/dev/null || echo unknown; }
tmp_kb() { node replica "sudo -n du -sk $TMPDIR_NODE 2>/dev/null | cut -f1 || echo 0"; }

disk_use() {
  local when=$1 role line
  for role in source replica; do
    line=$(node "$role" "df -Pk /var/lib/mysql | tail -1" 2>/dev/null || echo "df failed")
    printf '%s %s block %s %s: %s\n' "$(date -u +%FT%TZ)" "$VARIANT" "$BLOCK" "$role $when" "$line" >> "$OUT/df.txt"
    log "disk $role $when: $line"
  done
}

purge_binlogs() {
  local st rf rp af
  st=$(replica_status 2>/dev/null) || st=""
  rf=$(field "$st" Duckdb_cdc_received_file)
  rp=$(field "$st" Duckdb_cdc_received_position)
  af=$(field "$st" Duckdb_cdc_applied_file)
  if [ -n "$af" ] && received_all "$rf" "$rp" "$af"; then
    if source_sql "PURGE BINARY LOGS BEFORE NOW()" > /dev/null; then
      log "purged the source binlogs before $BINLOG_AT (CDC received $rf:$rp)"
    else
      log "WARNING: PURGE BINARY LOGS failed on the source"
    fi
  else
    log "WARNING: binlogs kept: CDC received ${rf:-?}:${rp:-?}, applied file ${af:-?}, source at ${BINLOG_AT:-?}"
  fi
}

start_sampler() {
  local dir=$1 deadline
  deadline=$(( WARM_LIMIT_S + CATCHUP_TIMEOUT_S + CH_LIMIT_S + QUIET_TIMEOUT_S + CATCHUP_TIMEOUT_S + 600 ))
  node replica "sudo -n bash -c 'setsid nohup python3 $NODE_ROOT/sampler.py $dir $INTERVAL_S $SNAPSHOT_STILL_S $SNAPSHOT_MAX $SNAPSHOT_GAP_S $deadline $TMPDIR_NODE $DATADIR_NODE > $dir/sampler.out 2>&1 < /dev/null & echo \$! > $NODE_ROOT/sampler.pid'" || return 1
  node replica "sudo -n bash -c 'sleep 1; kill -0 \$(cat $NODE_ROOT/sampler.pid)'"
}

RUN_RC=0
CAP=0
STAND_ID=""
run_one() {
  local run=$1 label dir out_l json pre=0 warm_c=0 catch=0 killed=0 leftover=0 tmp_after=0 t0 order w
  local cdc_phase="" catchup_timeout="" driver_problem="" window_ran=0
  label=$PREFIX-$VARIANT-b$BLOCK-r$run
  dir=$NODE_ROOT/$label
  out_l=$OUT/$label
  json=$OUT/${PREFIX}_${VARIANT}_b${BLOCK}_r${run}.json
  order=$(( (BLOCK - 1) * RUNS + run ))
  if ! lifetime_allows; then
    log "run $label needs up to $(( (RUN_WORST_S + LIFETIME_MARGIN_S) / 60 )) min including the teardown margin, more than the stand's lifetime has left: the block ends here"
    return 3
  fi
  rm -rf "$out_l" "$json"
  mkdir -p "$out_l"
  w=0
  wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
  if [ "$w" -ne 0 ]; then
    log "WARNING: the replica is not caught up before run $label; restarting it"
    restart_replica "$CAP" || { log "the replica did not recover before run $label: the block ends here"; return 3; }
  fi
  pre=$CATCHUP_S
  stop_driver
  node client "rm -rf $dir && mkdir -p $dir" || { log "FAIL: could not prepare $dir on the client"; return 1; }
  node replica "sudo -n rm -rf $dir && sudo -n mkdir -p $dir" || { log "FAIL: could not prepare $dir on the replica"; return 1; }
  start_sampler "$dir" || { log "FAIL: the sampler did not start on the replica"; return 1; }
  log "run $label: warmup ${WARMUP_S}s with $TP_THREADS TPC-C threads"
  w=0
  driver bg "$dir" warm warm "$dir" "$WAREHOUSES" "$WARMUP_S" "$TP_THREADS" || w=1
  [ "$w" -ne 0 ] || wait_driver "$dir" warm "$WARM_LIMIT_S" || w=$?
  case $w in 0) ;; 2) driver_problem=warmup_timeout ;; *) driver_problem=warmup_failed ;; esac
  if [ -z "$driver_problem" ]; then
    w=0
    wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
    case $w in 0) warm_c=$CATCHUP_S ;; 2) cdc_phase=warmup ;; *) catchup_timeout=warmup ;; esac
  fi
  if [ -z "$driver_problem$cdc_phase$catchup_timeout" ]; then
    log "run $label: measured window ${MEASURE_S}s, $TP_THREADS TPC-C threads and $AP_THREADS query streams on the replica ($CH_QUERIES)"
    node replica "echo \$(( \$(date +%s) + $MEASURE_S )) | sudo -n tee $dir/armed > /dev/null" || log "WARNING: could not arm the gdb snapshots"
    window_ran=1
    w=0
    driver bg "$dir" ch ch "$dir" "$WAREHOUSES" "$MEASURE_S" "$TP_THREADS" "$AP_THREADS" "$CH_QUERIES" || w=1
    [ "$w" -ne 0 ] || wait_driver "$dir" ch "$CH_LIMIT_S" || w=$?
    node replica "sudo -n rm -f $dir/armed" || true
    case $w in 0) ;; 2) driver_problem=window_timeout ;; *) driver_problem=window_failed ;; esac
    killed=$(quiesce_replica 2>/dev/null || echo 0)
    t0=$(date +%s)
    while :; do
      leftover=$(ap_queries)
      [ "$leftover" != 0 ] || break
      if [ $(( $(date +%s) - t0 )) -ge "$QUIET_TIMEOUT_S" ]; then log "WARNING: $leftover queries of $AP_USER still run on the replica ${QUIET_TIMEOUT_S}s after the run"; break; fi
      sleep "$POLL_S"
    done
    case $leftover in '' | *[!0-9]*) leftover=-1 ;; esac
    w=0
    wait_caught_up "$CATCHUP_TIMEOUT_S" || w=$?
    case $w in 0) catch=$CATCHUP_S ;; 2) cdc_phase=after_window ;; *) catchup_timeout=after_window ;; esac
  fi
  tmp_after=$(tmp_kb)
  node replica "sudo -n touch $dir/stop" || true
  t0=$(date +%s)
  until node replica "sudo -n grep -q ' stop\$' $dir/sampler.log" 2>/dev/null; do
    if [ $(( $(date +%s) - t0 )) -ge "$SAMPLER_STOP_S" ]; then log "WARNING: the sampler of $label did not stop on its own"; break; fi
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
    "stand_id": "$STAND_ID", "prefix": "$PREFIX",
    "cap_bytes": $( [ "$VARIANT" = B ] && echo "$CAP_BYTES" || echo 0 ),
    "settings": dict(zip(["max_temp_directory_size", "memory_limit", "max_threads", "temp_directory", "datadir"], settings)),
    "warehouses": $WAREHOUSES, "tp_threads": $TP_THREADS, "ap_threads": $AP_THREADS,
    "warmup_s": $WARMUP_S, "measure_s": $MEASURE_S, "interval_s": $INTERVAL_S, "stall_s": $STALL_S,
    "snapshot_still_s": $SNAPSHOT_STILL_S, "catchup_timeout_s": $CATCHUP_TIMEOUT_S, "q15_view": $Q15_VIEW, "ch_queries": "$CH_QUERIES",
    "pre_catchup_s": $pre, "warm_catchup_s": $warm_c, "catchup_s": $catch,
    "window_ran": $( [ "$window_ran" = 1 ] && echo True || echo False ),
    "catchup_ok": $( [ -z "$cdc_phase$catchup_timeout" ] && echo True || echo False ),
    "catchup_timeout": $( [ -n "$catchup_timeout" ] && echo True || echo False ), "catchup_timeout_phase": "$catchup_timeout",
    "driver_problem": "$driver_problem",
    "final_binlog_at": "$BINLOG_AT", "final_received_at": "$LAST_RECEIVED_AT",
    "killed_queries": int("${killed:-0}" or 0), "leftover_queries": $leftover, "tmp_after_kb": int("${tmp_after:-0}" or 0),
    "cdc_error": $( [ -n "$cdc_phase" ] && echo True || echo False ), "cdc_error_detected": "$cdc_phase",
    "cdc_error_message": sys.argv[2],
}, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  w=0
  python3 -I "$here/spill_run.py" --dir "$out_l" --label "$label" --out "$json" || w=$?
  [ "$w" -eq 0 ] || RUN_RC=3
  if [ "$STRICT" = 1 ] && [ -n "$cdc_phase$catchup_timeout$driver_problem" ]; then RUN_RC=3; fi
  log "run $label done: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join("%s=%s" % (k, d.get(k)) for k in ("stopped","stall","longest_still_s","longest_still_raw_s","cdc_error","cdc_error_phase","catchup_timeout","driver_problem","data_age_mean_s","peak_tmp_gib","applied_tps","tpmc","queries","query_errors","query_errors_max_temp","error")))' "$json" 2>/dev/null || echo 'no result')"
  if recover_needed "$cdc_phase" "$catchup_timeout" "$driver_problem" "$leftover"; then
    log "WARNING: run $label: ${cdc_phase:+CDC error ($cdc_phase) }${catchup_timeout:+catch-up timeout ($catchup_timeout) }${driver_problem:+driver $driver_problem }leftover queries $leftover; recorded, restarting the replica to recover"
    restart_replica "$CAP" || { log "the replica did not recover after run $label, whose result is recorded: the block ends here"; return 3; }
  fi
}

recover_needed() {
  [ -n "$1$2$3" ] || [ "$4" != 0 ]
}

LIFETIME_MARGIN_S=1500
lifetime_allows() {
  local env_file=$OUT/../../stand.env up
  if [ ! -f "$env_file" ]; then
    log "no stand.env above OUT: the lifetime of the stand is not checked"
    return 0
  fi
  up=$(sed -n 's/^UP_AT=//p' "$env_file" | head -1)
  case $up in
    '' | *[!0-9]*) log "stand.env has no usable UP_AT: the lifetime of the stand is not checked"; return 0 ;;
  esac
  case ${CDC_BENCH_MAX_HOURS:-} in
    '' | *[!0-9]*) log "CDC_BENCH_MAX_HOURS is not a whole number of hours: the lifetime of the stand is not checked"; return 0 ;;
  esac
  [ $(( $(date +%s) + RUN_WORST_S + LIFETIME_MARGIN_S )) -le $(( up + CDC_BENCH_MAX_HOURS * 3600 )) ]
}

do_block() {
  local cap counts r w
  case $VARIANT in A) cap=0 ;; B) cap=$CAP_BYTES ;; *) echo "variant must be A or B" >&2; exit 2 ;; esac
  case $BLOCK in '' | *[!0-9]* | 0) echo "block must be a positive number" >&2; exit 2 ;; esac
  log "block $BLOCK variant $VARIANT: worst case $(worst_minutes block) min with this environment"
  install_tools || return 1
  STAND_ID=$(stand_id)
  [ -n "$STAND_ID" ] || { log "FAIL: could not read the identity of the replica"; return 1; }
  disk_use before
  CAP=$cap
  restart_replica "$cap" || return 1
  counts=$(driver counts)
  load_complete "$counts" || { log "FAIL: TPC-C is not loaded on both sides (run the load action): $(printf '%s' "$counts" | tr '\n' ' ')"; return 1; }
  for r in $(seq 1 "$RUNS"); do
    w=0
    run_one "$r" || w=$?
    if [ "$w" -eq 3 ]; then
      disk_use after
      return 3
    fi
    [ "$w" -eq 0 ] || return 1
  done
  purge_binlogs
  disk_use after
  return "$RUN_RC"
}

stand_id() {
  cat <<'EOF_ID' | node_script replica 2>/dev/null | head -1 | tr -cd 'A-Za-z0-9._-'
m=$(cat /etc/machine-id 2>/dev/null || true)
[ -n "$m" ] || m=$(cat /etc/hostname 2>/dev/null || hostname)
echo "$m"
EOF_ID
}

case $ACTION in
  load)
    trap stop_driver EXIT
    do_load
    ;;
  block)
    VARIANT=${1:-}
    BLOCK=${2:-}
    trap stop_driver EXIT
    do_block
    ;;
  standid)
    sid=$(stand_id)
    [ -n "$sid" ] || { echo "could not read the identity of the replica" >&2; exit 1; }
    echo "$sid"
    ;;
  *) usage >&2; exit 2 ;;
esac
