#!/bin/bash
# usage: lag.sh OUTDIR SECS REPADDR ; raw samples every 5 s: epoch|name|value
. $HOME/bench/env; OUT=$1; SECS=$2; REP=$3; end=$(( $(date +%s) + SECS ))
: > "$OUT/lag.raw"
while [ "$(date +%s)" -lt "$end" ]; do
  t=$(date +%s)
  mysql -h"$REP" -umonitor -p"$MON_PW" -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>/dev/null | awk -v t=$t '{print t"|"$1"|"$2}' >> "$OUT/lag.raw"
  sleep 1
done
