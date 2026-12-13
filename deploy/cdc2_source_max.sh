#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
OUT=$A/source_max
mkdir -p "$OUT"
exec 9>"$LOCK2"
clog "[source_max] waiting for the cluster-2 lock"
flock -x 9
ssql "SET GLOBAL max_prepared_stmt_count=1048576; SET GLOBAL max_connections=4000"
clog "[source_max] max_prepared_stmt_count $(ssql 'SELECT @@max_prepared_stmt_count') max_connections $(ssql 'SELECT @@max_connections')"
for spec in "4 32" "4 64" "4 128" "8 64" "8 128"; do
    set -- $spec
    P=$1; T=$2
    ssh_cli "cd /srv/cdc && . ./client_env.sh && for i in \$(seq 1 $P); do sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=8 --table-size=10000000 --threads=$T --rate=0 --time=90 --report-interval=10 --rand-seed=\$((4242 + i)) --rand-type=uniform --point-selects=0 --range-selects=off --index-updates=1 --non-index-updates=1 --delete-inserts=1 --mysql-ignore-errors=1213,1020,1205 run > /srv/cdc/smax_\$i.out 2>&1 & done; wait; cat /srv/cdc/smax_*.out" > "$OUT/p${P}_t${T}.out" 2>&1
    tps=$(awk '/transactions:/{gsub(/[()]/,"",$3); s+=$3; n++} END{printf "%d procs, %.1f tx/s", n, s}' "$OUT/p${P}_t${T}.out")
    cpu=$(ssh_src "top -bn1 | head -3 | tail -1")
    clog "[source_max] procs=$P threads/proc=$T -> $tps; src $cpu"
done
clog "[source_max] done"
