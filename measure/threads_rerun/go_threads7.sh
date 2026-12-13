#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
for T in warm_tmpfs ch_t0_tmpfs; do mkdir -p $A/raw/$T
  srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0'; sudo rm -f /root/io_sampler.txt /root/thread_sampler.txt; sudo nohup bash /tmp/io_sampler.sh 1000 >/dev/null 2>&1 & sudo nohup python3 /tmp/thread_sampler.py 1000 /root/thread_sampler.txt >/dev/null 2>&1 &"
  srep "mount | grep duckdb_tmp | cut -c1-70; sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads, @@global.duckdb_memory_limit'" > $A/raw/$T/settings.txt
  log "start $T (temp dir on tmpfs 8G, 0 threads)"
  bash $A/scripts/ch_step.sh $T 64 4 replica 300 120 > $A/raw/$T.out 2>&1
  for f in io_sampler.txt thread_sampler.txt; do srep "sudo cat /root/$f" > $A/raw/$T/$f; done
  log "end $T"
done
touch $A/go_threads7.done
