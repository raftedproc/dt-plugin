#!/usr/bin/env bash
set -u
cnf=$1
tables=$2
pause=$3
n=0
while :; do
  t=$(( n % tables + 1 ))
  if [ $(( n % 2 )) -eq 0 ]; then
    sql="SELECT k % 1000 AS b,COUNT(*),SUM(id),MAX(LENGTH(c)) FROM sbtest$t GROUP BY b ORDER BY 2 DESC LIMIT 5"
  else
    sql="SELECT k % 100 AS bucket,COUNT(*),AVG(LENGTH(pad)) FROM sbtest$t GROUP BY bucket ORDER BY bucket LIMIT 10"
  fi
  start=$(date +%s%N)
  if mariadb --defaults-extra-file="$cnf" -N -B -e "$sql" > /dev/null; then status=ok; else status=error; fi
  echo "query table=sbtest$t status=$status ms=$(( ($(date +%s%N) - start) / 1000000 ))"
  n=$(( n + 1 ))
  sleep "$pause"
done
