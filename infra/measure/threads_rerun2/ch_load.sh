#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun2; . $A/env.sh
L=$A/ch_load.log; W=${W:-100}
log() { echo "$(date -u +%FT%TZ) $*" | tee -a $L; }
T="warehouse district customer history new_order orders order_line item stock nation region supplier"
log "start W=$W"
ssrc "sudo mariadb sbtest -e 'SET SESSION sql_log_bin=0; DROP VIEW IF EXISTS revenue1; DROP TABLE IF EXISTS ${T// /,}'; sudo mariadb -N -e 'SHOW MASTER STATUS'" | tee -a $L
srep "sudo mariadb sbtest -e 'DROP VIEW IF EXISTS revenue1; DROP TABLE IF EXISTS ${T// /,}'" 2>&1 | tee -a $L
scli ". ~/bench/env; export GO_TPC_PASSWORD=\$BENCH_PW; cd ~/gotpc; C=\"-H \$SRC_ADDR -P 3306 -U bench -D sbtest --conn-params sql_log_bin=0\"; (time ./go-tpc tpcc --warehouses $W prepare -T 16 --no-check \$C) > prep_tpcc.log 2>&1; echo tpcc_rc=\$?; (time ./go-tpc ch prepare \$C) > prep_ch.log 2>&1; echo ch_rc=\$?; tail -3 prep_tpcc.log; tail -3 prep_ch.log" 2>&1 | tee -a $L
ssrc "sudo mariadb sbtest -e 'SET SESSION sql_log_bin=0; ALTER TABLE history ADD COLUMN h_pk BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY'; sudo mariadb -N -e 'SHOW MASTER STATUS'" 2>&1 | tee -a $L
log "source ready; creating replica tables"
for t in $T; do
  ddl=$(ssrc "sudo mariadb -N -e 'SHOW CREATE TABLE sbtest.$t'" | cut -f2- | sed 's/ENGINE=InnoDB/ENGINE=DuckDB/;s/ AUTO_INCREMENT=[0-9]*//' | sed 's/\\n/ /g;s/\\t/ /g' | tr -d '`')
  srep "sudo mariadb sbtest -e \"$ddl\"" >> $L 2>&1 && log "rep $t ok" || log "rep $t FAIL"
done
log "copying data"
scli ". ~/bench/env; rm -f ~/ch_load.done; for t in $T; do ( s=\$(date +%s); mariadb-dump -h \$SRC_ADDR -ubench -p\$BENCH_PW --skip-ssl --single-transaction --quick --no-create-info --skip-add-locks --skip-disable-keys --skip-triggers sbtest \$t 2>~/chdump_\$t.err | mariadb -h \$REP_ADDR -uloader -p\$BENCH_PW --skip-ssl sbtest 2>~/chload_\$t.err; echo \"\$t rc=\$? secs=\$((\$(date +%s)-s))\" >> ~/ch_load.done ) & done; wait; cat ~/ch_load.done; cat ~/chload_*.err | head -5" 2>&1 | tee -a $L
for t in $T; do echo "$t src=$(ssrc "sudo mariadb -N -e 'select count(*) from sbtest.$t'") rep=$(srep "sudo mariadb -N -e 'select count(*) from sbtest.$t'")"; done | tee -a $L
srep "sudo mariadb -e \"GRANT SELECT, CREATE VIEW, SHOW VIEW, DROP ON sbtest.* TO app@'%'\"; sudo mariadb -N -e \"SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_state','Duckdb_cdc_pending_records')\"" | tee -a $L
log DONE
