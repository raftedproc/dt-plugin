#!/bin/bash
set -u
H=$HOME/bench-artifacts/cdc-limits/threads_rerun2; . $H/env.sh
TAG=$1; TP=$2; AP=$3; ROUTE=$4; SECS=${5:-300}; WARM=${6:-120}
D=$H/raw/$TAG; mkdir -p $D/src $D/rep $D/cli; LOG=$D/step.log
log(){ echo "$(date -u +%T) $*" | tee -a $LOG; }
st(){ srep "sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_$1'\"" 2>/dev/null | cut -f2; }
wait_catchup(){ local t0=$(date +%s); while :; do p=$(st pending_records); s=$(st state); [ "$p" = 0 ] && [ "$s" = RUNNING ] && { log "caught up ($(( $(date +%s)-t0 )) s)"; return 0; }; [ "$s" = ERROR ] && { log "CDC ERROR $(st error)"; return 2; }; [ $(( $(date +%s)-t0 )) -gt 900 ] && { log "catch-up timeout $p"; return 1; }; sleep 5; done; }
ADM="mysql -h127.0.0.1 -P6032 -uadmin -padmin -N"
RULE="DELETE FROM mysql_query_rules;"
[ "$ROUTE" = replica ] && RULE="$RULE INSERT INTO mysql_query_rules (rule_id, active, proxy_port, destination_hostgroup, apply) VALUES (1,1,6034,30,1);"
scli "$ADM -e \"$RULE LOAD MYSQL QUERY RULES TO RUNTIME; SELECT * FROM stats_mysql_query_digest_reset LIMIT 0;\"" > /dev/null 2>&1
log "ch step $TAG TP=$TP AP=$AP route=$ROUTE secs=$SECS"
wait_catchup
G=". ~/bench/env; export GO_TPC_PASSWORD=\$APP_PW; cd ~/gotpc; mkdir -p ~/results/$TAG"
log "warm $WARM s TP only"
scli "$G; ./go-tpc tpcc --warehouses 100 -T $TP --time ${WARM}s --interval 30s -H 127.0.0.1 -P 6033 -U app -D sbtest --ignore-error run > ~/results/$TAG/warm.log 2>&1"
wait_catchup
for m in ssrc srep scli; do $m "rm -rf ~/col; nohup bash ~/bench/collect.sh ~/col $((SECS+40)) >/dev/null 2>&1 &"; done
scli "nohup bash ~/bench/lag.sh ~/results/$TAG $((SECS+40)) \$(. ~/bench/env; echo \$REP_ADDR) >/dev/null 2>&1 &"
echo "APPLIED_BEFORE $(st applied) $(date +%s)" > $D/positions.txt
log "measure $SECS s"
if [ "$AP" -gt 0 ]; then
  scli "$G; ./go-tpc ch --warehouses 100 -T $TP -t $AP --time ${SECS}s --interval 30s -H 127.0.0.1 -P 6033 -U app -D sbtest --ap-host 127.0.0.1 --ap-port 6034 --ignore-error run > ~/results/$TAG/gotpc.log 2>&1"
else
  scli "$G; ./go-tpc tpcc --warehouses 100 -T $TP --time ${SECS}s --interval 30s -H 127.0.0.1 -P 6033 -U app -D sbtest --ignore-error run > ~/results/$TAG/gotpc.log 2>&1"
fi
echo "APPLIED_END $(st applied) $(date +%s)" >> $D/positions.txt
scli "$ADM -e 'SELECT hostgroup, SUM(count_star) FROM stats_mysql_query_digest GROUP BY hostgroup'" > $D/per-hostgroup.txt 2>/dev/null
wait_catchup
echo "APPLIED_CAUGHT $(st applied) $(date +%s)" >> $D/positions.txt
sleep 45
ssrc "tar czf - -C ~ col" | tar xzf - -C $D/src; srep "tar czf - -C ~ col" | tar xzf - -C $D/rep; scli "tar czf - -C ~ col" | tar xzf - -C $D/cli
scli "tar czf - -C ~/results $TAG" | tar xzf - -C $D
grep -E "tpmC|_ERR|^\[Summary\] Q" $D/$TAG/gotpc.log | tee -a $LOG >/dev/null
log "done"; touch $D/DONE
