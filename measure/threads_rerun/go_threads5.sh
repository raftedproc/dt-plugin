#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
until [ -f $A/go_threads4.done ]; do sleep 15; done
T=ch_t0_f; mkdir -p $A/raw/$T
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0; SET GLOBAL duckdb_memory_limit=17179869184'; sudo rm -f /root/io_sampler.txt /root/thread_sampler.txt /root/gdb_1.txt /root/gdb_2.txt; sudo nohup bash /tmp/io_sampler.sh 1000 >/dev/null 2>&1 & sudo nohup python3 /tmp/thread_sampler.py 1000 /root/thread_sampler.txt >/dev/null 2>&1 &"
srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads, @@global.duckdb_memory_limit'" > $A/raw/$T/settings.txt
log "start $T $(cat $A/raw/$T/settings.txt) (thread sampler, 2 gdb snapshots)"
bash $A/scripts/ch_step.sh $T 64 4 replica 300 120 > $A/raw/$T.out 2>&1 &
sleep 400
srep "sudo gdb -p \$(pgrep -x mariadbd | head -1) -batch -ex 'set pagination off' -ex 'thread apply all bt 14' > /root/gdb_1.txt 2>&1; true" 
log "gdb 1 done"
sleep 45
srep "sudo gdb -p \$(pgrep -x mariadbd | head -1) -batch -ex 'set pagination off' -ex 'thread apply all bt 14' > /root/gdb_2.txt 2>&1; true"
log "gdb 2 done"
wait
for f in io_sampler.txt thread_sampler.txt gdb_1.txt gdb_2.txt; do srep "sudo cat /root/$f" > $A/raw/$T/$f; done
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0'"
log "end $T"; touch $A/go_threads5.done
