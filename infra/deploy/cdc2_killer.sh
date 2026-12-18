#!/bin/bash
OUT=$1
ARM=$2
COUNT=$3
mkdir -p "$OUT"
sleep "$ARM"
for k in $(seq 1 "$COUNT"); do
    sleep $((RANDOM % 41 + 25))
    pid=$(pgrep -x mariadbd | head -1)
    stage=$(sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_apply_stage'" 2>/dev/null | awk '{print $2}')
    applied=$(sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_applied'" 2>/dev/null | awk '{print $2}')
    wal=$(stat -c %s /var/lib/mysql/__duckdb.db.wal 2>/dev/null || echo 0)
    echo "k=$k at=$(date +%s.%N) pid=$pid stage=$stage applied=$applied wal=$wal" >> "$OUT/kills.txt"
    sudo kill -9 "$pid"
    sleep 3
    sudo systemctl start mariadb
    for i in $(seq 1 180); do sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
    sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON" >> "$OUT/kills.txt" 2>&1
    echo "k=$k up_at=$(date +%s.%N)" >> "$OUT/kills.txt"
done
echo done >> "$OUT/kills.txt"
