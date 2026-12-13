#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
for s in "ch_t4_e 4 17179869184" "ch_t0_m24 0 25769803776"; do set -- $s
  srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=$2; SET GLOBAL duckdb_memory_limit=$3'; sudo rm -f /root/io_sampler.txt; sudo nohup bash /tmp/io_sampler.sh 1000 >/dev/null 2>&1 &"
  mkdir -p $A/raw/$1; srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads, @@global.duckdb_memory_limit'" > $A/raw/$1/settings.txt
  log "start $1 $(cat $A/raw/$1/settings.txt)"
  bash $A/scripts/ch_step.sh $1 64 4 replica 300 120 > $A/raw/$1.out 2>&1
  srep "sudo cat /root/io_sampler.txt" > $A/raw/$1/io_sampler.txt
  log "end $1"
done
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0; SET GLOBAL duckdb_memory_limit=17179869184'"
log "all done"; touch $A/go_threads4.done
