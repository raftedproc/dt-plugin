#!/bin/bash
# step.sh TAG RATE MODE(none|replica-reports)  -> raw/TAG/{src,rep,cli,results}
set -u
H=$HOME/bench-artifacts/cdc-limits/threads_rerun2; . $H/env.sh
TAG=$1; RATE=$2; MODE=$3
TH=$(( RATE/10 )); [ -n "${TH_FIX:-}" ] && TH=$TH_FIX; [ -z "${TH_FIX:-}" ] && { [ $TH -lt 16 ] && TH=16; [ $TH -gt 1000 ] && TH=1000; }
REP_=0; [ "$MODE" = replica-reports ] && REP_=1; [ -n "${REPORTS_FIX:-}" ] && REP_=$REPORTS_FIX
D=$H/raw/$TAG; mkdir -p $D; LOG=$D/step.log
log(){ echo "$(date -u +%T) $*" | tee -a $LOG; }
st(){ srep "sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_$1'\"" 2>/dev/null | cut -f2; }
wait_catchup(){ local limit=$1 t0=$(date +%s)
  while :; do p=$(st pending_records); s=$(st state)
    [ "$p" = 0 ] && [ "$s" = RUNNING ] && { sleep 3; p2=$(st pending_records); [ "$p2" = 0 ] && { log "caught up ($(( $(date +%s)-t0 )) s)"; return 0; }; }
    [ "$s" = ERROR ] && { log "CDC ERROR: $(st error)"; return 2; }
    [ $(( $(date +%s)-t0 )) -gt $limit ] && { log "catch-up timeout pending=$p"; return 1; }
    sleep 10; done; }
df -h / | tail -1 | tee -a $LOG
log "step $TAG rate=$RATE threads=$TH mode=$MODE"
wait_catchup 900; echo $? > $D/catchup_before.rc
log "warm 180 s none"
scli "bash ~/bench/run.sh ${TAG}-warm none 0 180 $RATE $TH" > $D/warm.out 2>&1
wait_catchup 600; echo $? > $D/catchup_after_warm.rc
for m in ssrc srep scli; do $m "rm -rf ~/col; nohup bash ~/bench/collect.sh ~/col $(( ${MSECS:-300}+30 )) >/dev/null 2>&1 &" ; done
sleep 2
log "measure 300 s mode=$MODE"
echo "SRC_POS_BEFORE $(ssrc "sudo mariadb -N -e 'show master status'" | cut -f1,2)" > $D/positions.txt
st applied >> $D/positions.txt
scli "bash ~/bench/run.sh ${TAG} $MODE $REP_ ${MSECS:-300} $RATE $TH" > $D/measure.out 2>&1
sleep 35
echo "SRC_POS_AFTER $(ssrc "sudo mariadb -N -e 'show master status'" | cut -f1,2)" >> $D/positions.txt
for p in src rep cli; do mkdir -p $D/$p; done
ssrc "tar czf - -C ~ col" | tar xzf - -C $D/src; srep "tar czf - -C ~ col; true" | tar xzf - -C $D/rep; scli "tar czf - -C ~ col" | tar xzf - -C $D/cli
scli "tar czf - -C ~/results $TAG ${TAG}-warm" | tar xzf - -C $D
srep "cat ~/bench/recycle.log 2>/dev/null" > $D/recycle.log
cat $D/measure.out | tee -a $LOG
log "done"; touch $D/DONE
