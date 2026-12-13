#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
for s in "warm_t0 0" "ch_t0_a 0" "ch_t4_a 4" "ch_t4_b 4" "ch_t0_b 0"; do set -- $s
  [ -f $A/raw/$1/DONE ] && continue
  srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=$2'"
  mkdir -p $A/raw/$1; srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads'" > $A/raw/$1/max_threads.txt
  log "start $1 max_threads=$(cat $A/raw/$1/max_threads.txt)"
  bash $A/scripts/ch_step.sh $1 64 4 replica 300 120 > $A/raw/$1.out 2>&1
  log "end $1"
done
log "all done"; touch $A/go_threads.done
