#!/usr/bin/env bash
# Sample Duckdb_cdc_* counters once a second on the replica.
# usage: sample_cdc.sh OUT SECS
set -u
OUT=$1; SECS=$2
end=$(( $(date +%s) + SECS ))
: > "$OUT/cdc.raw"
while [ "$(date +%s)" -lt "$end" ]; do
  t=$(date +%s)
  mariadb -N -B -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>/dev/null \
    | awk -v t="$t" '{print t"|"$1"|"$2}' >> "$OUT/cdc.raw"
  sleep 1
done
