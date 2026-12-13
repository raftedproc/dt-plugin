#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
T=ch_t0_g; mkdir -p $A/raw/$T
srep 'sudo mount -t tmpfs -o size=8G,mode=0751,uid=$(id -u mysql),gid=$(id -g mysql) tmpfs /var/lib/mysql/duckdb_tmp && mount | grep duckdb_tmp'  > $A/raw/$T/mount.txt 2>&1
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0; SET GLOBAL duckdb_memory_limit=17179869184'; sudo rm -f /root/io_sampler.txt /root/thread_sampler.txt; sudo nohup bash /tmp/io_sampler.sh 1000 >/dev/null 2>&1 & sudo nohup python3 /tmp/thread_sampler.py 1000 /root/thread_sampler.txt >/dev/null 2>&1 &"
srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads, @@global.duckdb_memory_limit'" > $A/raw/$T/settings.txt
log "start $T 0 threads, duckdb_tmp on tmpfs 8G: $(cat $A/raw/$T/mount.txt | tail -1)"
bash $A/scripts/ch_step.sh $T 64 4 replica 300 120 > $A/raw/$T.out 2>&1
for f in io_sampler.txt thread_sampler.txt; do srep "sudo cat /root/$f" > $A/raw/$T/$f; done
srep "sudo umount /var/lib/mysql/duckdb_tmp; ls -la /var/lib/mysql/duckdb_tmp | wc -l"
log "end $T"; touch $A/go_threads6.done
