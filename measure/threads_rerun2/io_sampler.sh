#!/bin/bash
S=$1; end=$(( $(date +%s) + S )); P=$(pgrep -x mariadbd | head -1)
while [ $(date +%s) -lt $end ]; do
  t=$(date +%s)
  echo "$t tmp_kb=$(du -sk /var/lib/mysql/duckdb_tmp 2>/dev/null | cut -f1) db_b=$(stat -c %s /var/lib/mysql/__duckdb.db) wal_b=$(stat -c %s /var/lib/mysql/__duckdb.db.wal 2>/dev/null) wr_b=$(awk '/^write_bytes/{print $2}' /proc/$P/io)" >> ~/io_sampler.txt
  sleep 5
done
