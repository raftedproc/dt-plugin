#!/bin/bash
S=$1; OUT=$2; end=$(( $(date +%s) + S )); P=$(pgrep -x mariadbd | head -1)
while [ $(date +%s) -lt $end ]; do
  echo "$(date +%s) tmpA_kb=$(du -sk /var/lib/mysql/duckdb_tmp 2>/dev/null | cut -f1) tmpB_kb=$(du -sk /mnt/tmpdisk/duckdb_tmp 2>/dev/null | cut -f1) db_b=$(stat -c %s /var/lib/mysql/__duckdb.db) wr_b=$(awk '/^write_bytes/{print $2}' /proc/$P/io)" >> $OUT
  sleep 5
done
