#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun2; . $A/env.sh
log(){ echo "$(date -u +%FT%TZ) $*" >> $A/go.log; }
O="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
set_cond() {
  c=$1
  srep 'sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=OFF"; sleep 4; sudo systemctl stop mariadb'
  if [ "$c" = B ]; then srep 'printf "[mariadbd]\nduckdb-temp-directory=/mnt/tmpdisk/duckdb_tmp\n" | sudo tee /etc/mysql/mariadb.conf.d/z95-tmp.cnf >/dev/null'
  else srep 'sudo rm -f /etc/mysql/mariadb.conf.d/z95-tmp.cnf'; fi
  srep 'sudo systemctl start mariadb; sleep 15; sudo mariadb -N -e "SET GLOBAL duckdb_max_threads=0; SET GLOBAL duckdb_cdc_enabled=ON"'
  for i in $(seq 1 60); do s=$(srep "sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'\"" | cut -f2); p=$(srep "sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_pending_records'\"" | cut -f2); [ "$s" = RUNNING ] && [ "${p:-1}" = 0 ] && break; sleep 10; done
  log "condition $c ready: state=$s pending=$p temp_dir=$(srep "sudo mariadb -N -e 'SELECT @@global.duckdb_temp_directory'")"
}
run() {
  T=$1; mkdir -p $A/raw/$T
  srep "sudo rm -f /root/io_$T.txt /root/ts_$T.txt; sudo mkdir -p /root/gdb_$T; sudo nohup bash /tmp/io_sampler2.sh 1000 /root/io_$T.txt >/dev/null 2>&1 & sudo nohup python3 /tmp/thread_sampler2.py 1000 /root/ts_$T.txt /root/gdb_$T >/dev/null 2>&1 &"
  srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_threads, @@global.duckdb_memory_limit, @@global.duckdb_temp_directory'" > $A/raw/$T/settings.txt
  log "start $T $(cat $A/raw/$T/settings.txt)"
  bash $A/scripts/ch_step.sh $T 64 4 replica 300 120 > $A/raw/$T.out 2>&1
  srep "sudo pkill -x python3; sudo pkill -f io_sampler2.sh; true" >/dev/null 2>&1
  srep "sudo cat /root/io_$T.txt" > $A/raw/$T/io_sampler.txt
  srep "sudo cat /root/ts_$T.txt" > $A/raw/$T/thread_sampler.txt
  srep "sudo tar czf - -C /root gdb_$T" > $A/raw/$T/gdb.tgz 2>/dev/null
  log "end $T"
}
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_threads=0; SET GLOBAL duckdb_max_temp_directory_size=6442450944'"
log "condition C: temp cap 6 GiB, temp dir on data disk: $(srep "sudo mariadb -N -e 'SELECT @@global.duckdb_max_temp_directory_size, @@global.duckdb_temp_directory, @@global.duckdb_max_threads'")"
for n in 1 2 3 4 5 6; do run ab_C_r$n; done
srep "sudo mariadb -e 'SET GLOBAL duckdb_max_temp_directory_size=0'"
log "all done C"; touch $A/run_c.done
