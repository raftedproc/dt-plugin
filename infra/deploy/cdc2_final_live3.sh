#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
SO=${SO:?plugin path}
LABEL=${LABEL:?label}
RATES=${RATES:-"20000"}
DUR=${DUR:-360}
EXTRA=${EXTRA:-}
KILLS=${KILLS:-0}
CHECK=${CHECK:-1}
QUERYLOOP=${QUERYLOOP:-0}
DROPIN=/etc/mysql/mariadb.conf.d/zzz-par.cnf
exec 9>"$LOCK2"
clog "[$LABEL] waiting for the cluster-2 lock"
flock -x 9
ssql "SET GLOBAL max_prepared_stmt_count=1048576; SET GLOBAL max_connections=4000"
clog "[$LABEL] lock held; src max_prepared_stmt_count $(ssql 'SELECT @@max_prepared_stmt_count'); plugin $(sha256sum "$SO" | cut -c1-16) extra '$EXTRA' kills $KILLS"
"${SCP[@]}" "$SO" "ubuntu@$REP:/tmp/ha_duckdb_live.so" || exit 1
"${SCP[@]}" "$HERE/${KILLER:-cdc2_killer.sh}" "ubuntu@$REP:/srv/cdc/killer.sh" || exit 1
ssh_rep "sudo cp -p /usr/lib/mysql/plugin/ha_duckdb.so /srv/cdc/ha_duckdb_before_$LABEL.so && sudo install -m 0644 /tmp/ha_duckdb_live.so /usr/lib/mysql/plugin/ha_duckdb.so && printf '[mariadbd]\n%s\n' '$(echo "$EXTRA" | tr ';' '\n')' | sudo tee $DROPIN >/dev/null"
for R in $RATES; do
    RUN=${LABEL}_$R
    mkdir -p "$A/$RUN"
    if [ "$KILLS" -gt 0 ]; then
        ssh_rep "rm -rf /srv/cdc/killout; nohup bash /srv/cdc/killer.sh /srv/cdc/killout 90 $KILLS ${KILL_MINB:-1} > /dev/null 2>&1 < /dev/null & echo \$! > /srv/cdc/killer.pid"
    fi
    ( while :; do echo "$(date +%s.%N) $(rsql "SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_pending_records','Duckdb_cdc_applied','Duckdb_cdc_received')" | tr '\t\n' '= ')"; sleep 1; done ) > "$A/$RUN/probe_1s.txt" 2>/dev/null &
    PROBE=$!
    QSTOP=
    if [ "$QUERYLOOP" = 1 ]; then
        "${SCP[@]}" "$HERE/cdc_ckpt_queryloop.sh" "ubuntu@$REP:/srv/cdc/queryloop.sh" || exit 1
        ssh_rep "rm -rf /srv/cdc/queryloop; nohup bash /srv/cdc/queryloop.sh /srv/cdc/queryloop > /dev/null 2>&1 < /dev/null & sleep 1; cat /srv/cdc/queryloop/pid"
        ( until [ -f "$A/$RUN/rate_$R/cdc_at_end.txt" ]; do sleep 2; done; ssh_rep 'kill $(cat /srv/cdc/queryloop/pid)' ) &
        QSTOP=$!
    fi
    RUN=$RUN STEPS=$R DURATION=$DUR DRAIN_MAX=${DRAIN_MAX:-2400} CHECK=$CHECK bash "$HERE/cdc2_05_ladder_mp.sh"
    kill $PROBE 2>/dev/null
    if [ -n "$QSTOP" ]; then
        kill $QSTOP 2>/dev/null
        ssh_rep 'kill $(cat /srv/cdc/queryloop/pid) 2>/dev/null; true'
        "${SCP[@]}" -r "ubuntu@$REP:/srv/cdc/queryloop" "$A/$RUN/" >/dev/null 2>&1
    fi
    ssh_rep "sudo mariadb -N -e \"SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc%'\"" > "$A/$RUN/replica_cdc_variables.txt" 2>&1
    if [ "$KILLS" -gt 0 ]; then
        ssh_rep 'p=$(cat /srv/cdc/killer.pid 2>/dev/null); [ -n "$p" ] && kill $p 2>/dev/null; echo "killer stopped at end of run" >> /srv/cdc/killout/kills.txt; true'
    fi
    "${SCP[@]}" -r "ubuntu@$REP:/srv/cdc/killout" "$A/$RUN/" >/dev/null 2>&1
    for n in 1 2 3 4 5 6 7 8; do
        echo "sbtest$n $(rsql "SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_bench.sbtest$n" | tr '\t' ' ') src $(ssql "SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_bench.sbtest$n" | tr '\t' ' ')"
    done > "$A/$RUN/row_counts.txt" 2>&1
    rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" > "$A/$RUN/cdc_final.txt" 2>&1
    ssh_rep "sudo stat -c '%n %s' /var/lib/mysql/__duckdb.db /var/lib/mysql/__duckdb.db.wal; ps -o rss= -C mariadbd | head -1" > "$A/$RUN/replica_size.txt" 2>&1
    ssql "SHOW MASTER STATUS" | awk '{print $1, $2}' > "$A/$RUN/head_final.txt"
done
ssh_rep "sudo rm -f $DROPIN; sudo install -m 0644 /srv/cdc/ha_duckdb_before_$LABEL.so /usr/lib/mysql/plugin/ha_duckdb.so"
clog "[$LABEL] done; plugin restored"
flock -u 9
