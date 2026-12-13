#!/bin/bash
set -u
H=$HOME/bench-artifacts/cdc-limits/threads_rerun2; . $H/env.sh
TAG=$1; MODE=$2; FILL=${3:-900}; DSECS=${4:-300}
REP_=0; [ "$MODE" = replica-reports ] && REP_=1
D=$H/raw/$TAG; mkdir -p $D/src $D/rep $D/cli; LOG=$D/step.log
log(){ echo "$(date -u +%T) $*" | tee -a $LOG; }
st(){ srep "sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_$1'\"" 2>/dev/null | cut -f2; }
for i in $(seq 1 90); do [ "$(st pending_records)" = 0 ] && break; sleep 10; done
log "drain $TAG mode=$MODE fill=$FILL s"
srep "sudo mariadb -e 'SET GLOBAL duckdb_cdc_enabled=OFF'"
for i in $(seq 1 60); do [ "$(st state)" = STOPPED ] && break; sleep 1; done
log "cdc state $(st state), applied $(st applied)"
echo "SRC_POS_FILL_START $(ssrc "sudo mariadb -N -e 'show master status'" | cut -f1,2)" > $D/positions.txt
scli "bash ~/bench/run.sh ${TAG}-fill none 0 $FILL 0 64" > $D/fill.out 2>&1
echo "SRC_POS_FILL_END $(ssrc "sudo mariadb -N -e 'show master status'" | cut -f1,2)" >> $D/positions.txt
log "fill: $(grep transactions: $D/fill.out)"
for m in ssrc srep scli; do $m "rm -rf ~/col; nohup bash ~/bench/collect.sh ~/col $((DSECS+30)) >/dev/null 2>&1 &"; done
sleep 2
echo "APPLIED_BEFORE $(st applied) $(date +%s)" >> $D/positions.txt
scli "bash ~/bench/run.sh ${TAG} $MODE $REP_ $DSECS 1 1" > $D/measure.out 2>&1 &
sleep 3
srep "sudo mariadb -e 'SET GLOBAL duckdb_cdc_enabled=ON'"
log "cdc ON"
wait
echo "APPLIED_AFTER $(st applied) $(date +%s) pending=$(st pending_records) state=$(st state)" >> $D/positions.txt
sleep 35
ssrc "tar czf - -C ~ col" | tar xzf - -C $D/src; srep "tar czf - -C ~ col" | tar xzf - -C $D/rep; scli "tar czf - -C ~ col" | tar xzf - -C $D/cli
scli "tar czf - -C ~/results $TAG ${TAG}-fill" | tar xzf - -C $D
cat $D/measure.out $D/positions.txt | tee -a $LOG
log "done"; touch $D/DONE
