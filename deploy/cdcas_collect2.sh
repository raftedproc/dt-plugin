#!/bin/bash
# runs on a node: cdcas_collect.sh <outdir> <seconds> <role: src|rep|cli>
OUT=$1; SECS=$2; ROLE=$3
mkdir -p "$OUT"; cd "$OUT"
mpstat 1 "$SECS" > mpstat.txt 2>&1 &
iostat -x -d -t 1 "$SECS" > iostat.txt 2>&1 &
vmstat -t 1 "$SECS" > vmstat.txt 2>&1 &
if [ "$ROLE" != cli ]; then
  PID=$(pidof mariadbd | awk '{print $1}')
  [ -n "$PID" ] && pidstat -t -p "$PID" 2 $((SECS/2)) > pidstat.txt 2>&1 &
  ( end=$((SECS)); for i in $(seq 1 $end); do
      echo "T $(date +%s.%N)"
      sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>&1
      echo "WAL $(sudo stat -c %s /var/lib/mysql/__duckdb.db.wal 2>/dev/null || echo 0) DB $(sudo stat -c %s /var/lib/mysql/__duckdb.db 2>/dev/null || echo 0)"
      echo "RSS $(awk '/VmRSS/{print $2}' /proc/$PID/status 2>/dev/null)"
      sleep 1
    done > cdc_status.txt ) &
fi
wait
