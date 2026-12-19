#!/usr/bin/env bash
set -euo pipefail

CNF_DIR=${SPILL_CNF_DIR:-/srv/cdc-bench/bench}
DB=${SPILL_DB:-cdc_bench}
SRC_CNF=$CNF_DIR/source.cnf
REP_CNF=$CNF_DIR/replica.cnf
TPCC_TABLES="warehouse district customer history new_order orders order_line item stock"
CH_TABLES="nation region supplier"
ALL_TABLES="$TPCC_TABLES $CH_TABLES"

cnf() { sudo -n sed -n "s/^$2=//p" "$1" | head -1; }
stamp() { local line; while IFS= read -r line; do printf '%(%s)T %s\n' -1 "$line"; done; }
src_sql() { sudo -n mariadb --defaults-extra-file="$SRC_CNF" -NB "$DB" "$@"; }
rep_sql() { sudo -n mariadb --defaults-extra-file="$REP_CNF" -NB "$DB" "$@"; }

endpoints() {
  SRC_HOST=$(cnf "$SRC_CNF" host)
  SRC_PORT=$(cnf "$SRC_CNF" port)
  SRC_USER=$(cnf "$SRC_CNF" user)
  REP_HOST=$(cnf "$REP_CNF" host)
  REP_PORT=$(cnf "$REP_CNF" port)
  APP_USER=$(cnf "$REP_CNF" user)
  PW=$(cnf "$SRC_CNF" password)
  [ -n "$SRC_HOST" ] && [ -n "$REP_HOST" ] && [ -n "$PW" ] || { echo "cannot read the endpoints from $SRC_CNF and $REP_CNF" >&2; exit 1; }
  SRC_PORT=${SRC_PORT:-3306}
  REP_PORT=${REP_PORT:-3306}
}

mode=${1:?mode}
shift
case $mode in
  bg)
    dir=$1
    name=$2
    shift 2
    rm -f "$dir/$name.rc"
    setsid nohup bash "$0" mark "$dir/$name.rc" "$@" > "$dir/$name.log" 2>&1 < /dev/null &
    echo $! > "$dir/$name.pid"
    ;;
  mark)
    rcf=$1
    shift
    rc=0
    bash "$0" "$@" || rc=$?
    echo "$rc" > "$rcf"
    ;;
  check)
    if command -v go-tpc > /dev/null; then
      v=$(go-tpc version 2>/dev/null | sed -n 's/^Release version: //p' || true)
      echo "gotpc=${v:-unknown}"
    else
      echo "gotpc=missing"
    fi
    echo "apuser=$(cnf "$REP_CNF" user)"
    echo "source=$(src_sql -e 'select 1' 2>/dev/null || echo failed)"
    echo "replica=$(rep_sql -e 'select 1' 2>/dev/null || echo failed)"
    ;;
  binlog)
    src_sql -e 'SHOW MASTER STATUS' | cut -f1,2
    ;;
  counts)
    for t in $ALL_TABLES; do
      s=$(src_sql -e "select count(*) from $t" 2>/dev/null || echo missing)
      r=$(rep_sql -e "select count(*) from $t" 2>/dev/null || echo missing)
      echo "$t $s $r"
    done
    echo "h_pk $(src_sql -e "select count(*) from information_schema.columns where table_schema='$DB' and table_name='history' and column_name='h_pk'" 2>/dev/null || echo 0) $(rep_sql -e "select count(*) from information_schema.columns where table_schema='$DB' and table_name='history' and column_name='h_pk'" 2>/dev/null || echo 0)"
    ;;
  drop)
    list=$(echo "$ALL_TABLES" | tr ' ' ',')
    src_sql -e "SET SESSION sql_log_bin=0; DROP VIEW IF EXISTS revenue1; DROP TABLE IF EXISTS $list"
    rep_sql -e "DROP VIEW IF EXISTS revenue1; DROP TABLE IF EXISTS $list"
    ;;
  prepare)
    w=$1
    threads=$2
    endpoints
    go-tpc tpcc prepare --warehouses "$w" -T "$threads" --no-check -H "$SRC_HOST" -P "$SRC_PORT" -U "$SRC_USER" -p "$PW" -D "$DB" --conn-params sql_log_bin=0
    go-tpc ch prepare --warehouses "$w" -H "$SRC_HOST" -P "$SRC_PORT" -U "$SRC_USER" -p "$PW" -D "$DB" --conn-params sql_log_bin=0
    src_sql -e "SET SESSION sql_log_bin=0; ALTER TABLE history ADD COLUMN h_pk BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY"
    ;;
  ddl)
    for t in $ALL_TABLES; do
      ddl=$(src_sql -e "SHOW CREATE TABLE $t" | cut -f2- | sed -e 's/ENGINE=InnoDB/ENGINE=DuckDB/' -e 's/ AUTO_INCREMENT=[0-9]*//' -e 's/\\n/ /g' -e 's/\\t/ /g' | tr -d '`')
      [ -n "$ddl" ] || { echo "empty DDL for $t" >&2; exit 1; }
      rep_sql -e "DROP TABLE IF EXISTS $t; $ddl"
      echo "created $t"
    done
    ;;
  view)
    rep_sql -e "CREATE OR REPLACE VIEW revenue1 (supplier_no, total_revenue) AS SELECT mod((s_w_id * s_i_id),10000) AS supplier_no, sum(ol_amount) AS total_revenue FROM order_line, stock WHERE ol_i_id = s_i_id AND ol_supply_w_id = s_w_id AND ol_delivery_d >= '2007-01-02 00:00:00.000000' GROUP BY mod((s_w_id * s_i_id),10000)"
    ;;
  copy)
    dir=$1
    par=$2
    pids=()
    names=()
    status=0
    reap() {
      if ! wait "${pids[0]}"; then echo "copy of ${names[0]} failed, see $dir/copy_${names[0]}.log" >&2; status=1; fi
      pids=("${pids[@]:1}")
      names=("${names[@]:1}")
    }
    for t in order_line stock customer history orders new_order item district warehouse nation region supplier; do
      if [ "${#pids[@]}" -ge "$par" ]; then reap; fi
      (
        set -o pipefail
        s=$(date +%s)
        sudo -n mariadb-dump --defaults-extra-file="$SRC_CNF" --single-transaction --quick --no-create-info \
          --skip-add-locks --skip-disable-keys --skip-triggers "$DB" "$t" \
          | sudo -n mariadb --defaults-extra-file="$REP_CNF" "$DB"
        echo "$t seconds=$(( $(date +%s) - s ))"
      ) > "$dir/copy_$t.log" 2>&1 &
      pids+=("$!")
      names+=("$t")
    done
    while [ "${#pids[@]}" -gt 0 ]; do reap; done
    cat "$dir"/copy_*.log
    exit "$status"
    ;;
  warm)
    dir=$1
    w=$2
    secs=$3
    tp=$4
    endpoints
    echo "start $(date +%s)" > "$dir/warm.times"
    go-tpc tpcc run --warehouses "$w" -T "$tp" --time "${secs}s" --interval 5s -H "$SRC_HOST" -P "$SRC_PORT" -U "$APP_USER" -p "$PW" -D "$DB" --ignore-error 2>&1 | stamp > "$dir/warm.out"
    echo "end $(date +%s)" >> "$dir/warm.times"
    ;;
  ch)
    dir=$1
    w=$2
    secs=$3
    tp=$4
    ap=$5
    queries=${6:-q1,q2,q3,q4,q5,q6,q7,q8,q9,q10,q11,q12,q13,q14,q15,q16,q17,q18,q19,q20,q21,q22}
    endpoints
    echo "start $(date +%s)" > "$dir/ch.times"
    go-tpc ch run --warehouses "$w" -T "$tp" -t "$ap" --queries "$queries" --time "${secs}s" --interval 5s -H "$SRC_HOST" -P "$SRC_PORT" -U "$APP_USER" -p "$PW" -D "$DB" \
      --ap-host "$REP_HOST" --ap-port "$REP_PORT" --ignore-error 2>&1 | stamp > "$dir/ch.out"
    echo "end $(date +%s)" >> "$dir/ch.times"
    ;;
  *)
    echo "unknown mode $mode" >&2
    exit 2
    ;;
esac
