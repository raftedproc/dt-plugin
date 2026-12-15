#!/usr/bin/env bash
set -eu
db=${BENCH_DATABASE:-cdc_bench}
tables=$(sudo -n mariadb -NBe "select table_name from information_schema.tables where table_schema='$db' and table_name like 'sbtest%' order by table_name")
for t in $tables; do
  echo "count_$t=$(sudo -n mariadb -NBe "select count(*) from $db.$t")"
done
