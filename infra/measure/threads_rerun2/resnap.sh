#!/bin/bash
A=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun2; . $A/env.sh; . $A/secrets.env
STREAM=${STREAM:?}; L=$A/resnap_$STREAM.log
log() { echo "$(date -u +%FT%TZ) $*" | tee -a $L; }
CH="warehouse district customer history new_order orders order_line item stock nation region supplier"
SB="sbtest1 sbtest2 sbtest3 sbtest4 sbtest5 sbtest6 sbtest7 sbtest8"
ssrc "sudo mariadb sbtest -e 'SET SESSION sql_log_bin=0; DROP VIEW IF EXISTS revenue1'"
srep "sudo mariadb -e 'SET GLOBAL duckdb_cdc_enabled=OFF'; sleep 5; sudo mariadb sbtest -e 'DROP VIEW IF EXISTS revenue1'"
P1=$(ssrc "sudo mariadb -N -e 'SHOW MASTER STATUS'" | cut -f1,2); sleep 10; P2=$(ssrc "sudo mariadb -N -e 'SHOW MASTER STATUS'" | cut -f1,2)
[ "$P1" = "$P2" ] || { log "source not quiet: $P1 -> $P2"; exit 1; }
echo "$P1" > $A/snapshot_position_$STREAM.txt; log "position $P1"
for t in $SB; do n=${t#sbtest}; srep "sudo mariadb sbtest -e \"DROP TABLE IF EXISTS $t; CREATE TABLE $t (id INT NOT NULL, k INT NOT NULL DEFAULT 0, c CHAR(120) NOT NULL DEFAULT '', pad CHAR(60) NOT NULL DEFAULT '', PRIMARY KEY (id), KEY k_$n (k)) ENGINE=DuckDB\"" || { log "create $t failed"; exit 1; }; done
for t in $CH; do
  ddl=$(ssrc "sudo mariadb -N -e 'SHOW CREATE TABLE sbtest.$t'" | cut -f2- | sed 's/ENGINE=InnoDB/ENGINE=DuckDB/;s/ AUTO_INCREMENT=[0-9]*//' | sed 's/\\n/ /g;s/\\t/ /g' | tr -d '`')
  srep "sudo mariadb sbtest -e \"DROP TABLE IF EXISTS $t; $ddl\"" || { log "create $t failed"; exit 1; }
done
log "tables recreated; copying"
scli ". ~/bench/env; rm -f ~/rs.done; for t in $SB $CH; do ( s=\$(date +%s); mariadb-dump -h \$SRC_ADDR -ubench -p\$BENCH_PW --skip-ssl --single-transaction --quick --no-create-info --skip-add-locks --skip-disable-keys --skip-triggers sbtest \$t 2>~/rsdump_\$t.err | mariadb -h \$REP_ADDR -uloader -p\$BENCH_PW --skip-ssl sbtest 2>~/rsload_\$t.err; echo \"\$t rc=\$? secs=\$((\$(date +%s)-s))\" >> ~/rs.done ) & done; wait; grep -vc 'rc=0' ~/rs.done; cat ~/rsload_*.err | head -3" 2>&1 | tee -a $L
for t in $SB $CH; do s=$(ssrc "sudo mariadb -N -e 'select count(*) from sbtest.$t'"); r=$(srep "sudo mariadb -N -e 'select count(*) from sbtest.$t'"); echo "$t $s $r"; [ "$s" = "$r" ] || { log "COUNT MISMATCH $t"; exit 1; }; done | tee -a $L
P3=$(ssrc "sudo mariadb -N -e 'SHOW MASTER STATUS'" | cut -f1,2); [ "$P1" = "$P3" ] || { log "source moved during copy: $P3"; exit 1; }
read -r FILE POS <<<"$P1"
srep "sudo sed -i 's/^duckdb-cdc-stream=.*/duckdb-cdc-stream=$STREAM/; s/^duckdb-cdc-source-file=.*/duckdb-cdc-source-file=$FILE/; s/^duckdb-cdc-source-position=.*/duckdb-cdc-source-position=$POS/' /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf; sudo grep -E 'stream|source-file|source-position' /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf; sudo systemctl stop mariadb; sudo find /var/lib/mysql/duckdb_cdc -mindepth 1 -delete; sudo systemctl start mariadb; sudo mariadb -e 'SET GLOBAL duckdb_cdc_enabled=ON'; sleep 10; sudo mariadb -N -e \"SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_state','Duckdb_cdc_error','Duckdb_cdc_applied')\"" 2>&1 | tee -a $L
log DONE
