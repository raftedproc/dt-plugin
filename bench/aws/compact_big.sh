#!/usr/bin/env bash
set -euo pipefail

ROWS=${ROWS:-20000000}
CHUNK=${CHUNK:-150000}
DB=${BENCH_DATABASE:-cdc_bench}
TABLE=${BIG_TABLE:-big_compact}
HOLD_S=${HOLD_S:-600}
SETTLE_S=${SETTLE_S:-300}
BACKLOG_TIMEOUT_S=${BACKLOG_TIMEOUT_S:-3600}
OUT=${OUT:-/tmp/compact_big}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
SHAPE=${1:?usage: compact_big.sh SHAPE WORKSPACE}
WS=${2:?usage: compact_big.sh SHAPE WORKSPACE}
run() { "$STAND" "$SHAPE" "$WS" ssh "$@"; }
sql_source() { run source "sudo -n mariadb -D $DB -NBe \"$1\""; }
run_script() { local role=$1 f rc; f=$(mktemp); cat > "$f"; "$STAND" "$SHAPE" "$WS" script "$role" "$f" && rc=0 || rc=$?; rm -f "$f"; return "$rc"; }
sql_replica() { run replica "sudo -n mariadb -NBe \"$1\""; }

mkdir -p "$OUT"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$OUT/events.log"; }

wait_backlog_zero() {
  local waited=0 b
  while :; do
    b=$(sql_replica "show global status like 'Duckdb_cdc_backlog_records'" | awk '{print $2}')
    [ "${b:-1}" = 0 ] && return 0
    [ "$waited" -lt "$BACKLOG_TIMEOUT_S" ] || { log "backlog $b after ${waited}s"; return 1; }
    sleep 10
    waited=$((waited + 10))
  done
}

db_bytes() { "$STAND" "$SHAPE" "$WS" script replica "$here/compact_probe.sh" | tr '\n' ' '; }

sampler_start() { "$STAND" "$SHAPE" "$WS" script replica "$here/compact_sampler_start.sh"; }

cleanup() {
  local rc=$?
  trap - EXIT
  run replica "sudo -n bash -c 'kill \$(cat /tmp/compact_big.pid) 2>/dev/null; kill \$(cat /tmp/compact_reader.pid) 2>/dev/null; true'" || true
  sql_source "drop table if exists $DB.$TABLE" || log "WARNING: could not drop $DB.$TABLE on the source"
  wait_backlog_zero || log "WARNING: the backlog did not clear after dropping $TABLE"
  exit "$rc"
}
trap cleanup EXIT

PACKET=${PACKET:-67108864}

wait_cdc_running() {
  local waited=0 st
  while :; do
    st=$(sql_replica "show global status like 'Duckdb_cdc_state'" | awk '{print $2}')
    [ "$st" = RUNNING ] && return 0
    [ "$waited" -lt 120 ] || { log "CDC state $st after ${waited}s"; return 1; }
    sleep 2
    waited=$((waited + 2))
  done
}

current=$(sql_replica "select @@global.max_allowed_packet")
if [ "$current" != "$PACKET" ]; then
  log "max_allowed_packet on the replica $current -> $PACKET (the applier needs a whole BINLOG statement to fit); restarting the CDC applier"
  sql_replica "set global max_allowed_packet=$PACKET"
  sql_replica "set global duckdb_cdc_enabled=OFF"
  sql_replica "set global duckdb_cdc_enabled=ON"
  wait_cdc_running || { log "FAIL: CDC did not return to RUNNING"; exit 1; }
fi

[ "$(sql_source "select count(*) from seq_1_to_3")" = 3 ] || { log "FAIL: the sequence engine (seq_N_to_M) is not available on the source"; exit 1; }

log "create $TABLE with $ROWS rows on the source"
sql_source "drop table if exists $DB.$TABLE"
sql_source "create table $DB.$TABLE (id bigint not null primary key, k int not null, c char(120) not null, pad char(60) not null) engine=InnoDB"
run_script source <<EOF
set -euo pipefail
lo=1
while [ \$lo -le $ROWS ]; do
  hi=\$((lo + $CHUNK - 1))
  [ \$hi -le $ROWS ] || hi=$ROWS
  sudo -n mariadb -D $DB -e "insert into $TABLE select seq, seq % 1000, repeat('x', 100), repeat('y', 50) from seq_\${lo}_to_\${hi}"
  lo=\$((hi + 1))
done
EOF
wait_backlog_zero
src=$(sql_source "select count(*) from $DB.$TABLE")
rep=$(sql_replica "select count(*) from $DB.$TABLE")
log "rows source=$src replica=$rep"
[ "$src" = "$rep" ] || { log "FAIL: replica differs after the initial load"; exit 1; }
before=$(db_bytes)
log "duckdb bytes before: $before"

sampler_start
log "reader holding a snapshot for ${HOLD_S}s"
run replica "sudo -n bash -c 'nohup mariadb -e \"start transaction with consistent snapshot; select count(*) from $DB.$TABLE; select sleep($HOLD_S)\" >/tmp/compact_reader.out 2>&1 & echo \$! > /tmp/compact_reader.pid'"
log "deleting half of the rows in chunks"
run_script source <<EOF
set -euo pipefail
lo=1
while [ \$lo -le $ROWS ]; do
  hi=\$((lo + $CHUNK - 1))
  sudo -n mariadb -D $DB -e "delete from $TABLE where id between \$lo and \$hi and id % 2 = 0"
  lo=\$((hi + 1))
done
EOF
wait_backlog_zero
mid=$(db_bytes)
log "duckdb bytes after deletes, reader still open: $mid"
sleep "$HOLD_S"
log "reader released, waiting ${SETTLE_S}s for compaction"
sleep "$SETTLE_S"
after=$(db_bytes)
log "duckdb bytes after settle: $after"

if [ "${RECLAIM:-0}" = 1 ]; then
  log "duckdb size before checkpoint: $(sql_replica "select run_in_duckdb('SELECT * FROM pragma_database_size()')")"
  log "duckdb_checkpoint(): $(sql_replica "select duckdb_checkpoint()")"
  reclaimed=$(db_bytes)
  log "duckdb bytes after checkpoint: $reclaimed"
  log "duckdb size after checkpoint: $(sql_replica "select run_in_duckdb('SELECT * FROM pragma_database_size()')")"
  extra=$((ROWS / 2))
  run_script source <<EOF
set -euo pipefail
lo=$((ROWS + 1))
end=$((ROWS + extra))
while [ \$lo -le \$end ]; do
  hi=\$((lo + $CHUNK - 1))
  [ \$hi -le \$end ] || hi=\$end
  sudo -n mariadb -D $DB -e "insert into $TABLE select seq, seq % 1000, repeat('x', 100), repeat('y', 50) from seq_\${lo}_to_\${hi}"
  lo=\$((hi + 1))
done
EOF
  wait_backlog_zero
  reused=$(db_bytes)
  log "duckdb bytes after re-inserting $extra rows: $reused"
  log "duckdb size after re-insert: $(sql_replica "select run_in_duckdb('SELECT * FROM pragma_database_size()')")"
fi

run replica "sudo -n kill \$(cat /tmp/compact_big.pid)"
run replica "cat /tmp/compact_big.csv" > "$OUT/samples.csv"
src=$(sql_source "select count(*) from $DB.$TABLE")
rep=$(sql_replica "select count(*) from $DB.$TABLE")
log "rows after: source=$src replica=$rep"
[ "$src" = "$rep" ] || { log "FAIL: replica differs after compaction"; exit 1; }
python3 -I - "$OUT/samples.csv" > "$OUT/pauses.txt" <<'PY'
import sys
prev = None
streak = 0
worst = 0
count = 0
for line in open(sys.argv[1]):
    parts = line.strip().split(",")
    if len(parts) != 3 or not parts[1]:
        continue
    ts, applied, backlog = int(parts[0]), float(parts[1]), float(parts[2] or 0)
    if prev is not None:
        if applied <= prev[1] and backlog > 0:
            streak += ts - prev[0]
            worst = max(worst, streak)
        else:
            if streak > 2:
                count += 1
            streak = 0
    prev = (ts, applied)
print("stalls_over_2s=%d longest_stall_s=%d" % (count + (1 if streak > 2 else 0), worst))
PY
cat "$OUT/pauses.txt"
log "done: before=$before mid=$mid after=$after"
