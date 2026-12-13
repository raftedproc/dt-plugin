#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0'; rm -f ~/io_sampler.txt; sudo nohup bash /tmp/io_sampler.sh 800 >/dev/null 2>&1 &"
mkdir -p $A/raw/ch_t0_d; srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads'" > $A/raw/ch_t0_d/max_threads.txt
log "start ch_t0_d (io sampler)"
bash $A/scripts/ch_step.sh ch_t0_d 64 4 replica 300 120 > $A/raw/ch_t0_d.out 2>&1
srep "cat ~/io_sampler.txt" > $A/raw/ch_t0_d/io_sampler.txt
log "end ch_t0_d"; touch $A/go_threads3.done
