#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
. "$A/secrets.env"
CNT=$(for n in 1 2 3 4 5 6 7 8; do ssql "SELECT COUNT(*) FROM cdc_bench.sbtest$n"; done | tr '\n' ' ')
clog "source row counts: $CNT"
POS1=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
sleep 5
POS2=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
[ "$POS1" = "$POS2" ] || { clog "binlog moved: $POS1 -> $POS2"; exit 1; }
echo "$POS1" > "$A/snapshot_position.txt"
clog "snapshot position $POS1, no writers running"
for n in 1 2 3 4 5 6 7 8; do
    ddl=$(ssql "SHOW CREATE TABLE cdc_bench.sbtest$n" | sed -n 's/^sbtest[0-9]*\t//p' | sed 's/ENGINE=InnoDB/ENGINE=DuckDB/' | sed 's/\\n/ /g;s/\\t/ /g' | tr -d '`')
    [ -n "$ddl" ] || { clog "no DDL for sbtest$n"; exit 1; }
    rsql "USE cdc_bench; $ddl" || { clog "create failed sbtest$n: $ddl"; exit 1; }
done
clog "replica tables: $(rsql "SELECT GROUP_CONCAT(table_name,':',engine) FROM information_schema.tables WHERE table_schema='cdc_bench'")"
clog "replica sbtest1 DDL: $(rsql "SHOW CREATE TABLE cdc_bench.sbtest1" | tr '\n' ' ' | cut -c1-400)"
cat > "$A/load.sh" <<EOL
#!/bin/bash
. /srv/cdc/client_env.sh
for n in 1 2 3 4 5 6 7 8; do
  ( s=\$(date +%s); mariadb-dump -h $SRC_PRIV -ubench -p\$SB_PW --single-transaction --quick --no-create-info --skip-add-locks --skip-disable-keys --skip-extended-insert=0 cdc_bench sbtest\$n 2>/srv/cdc/dump\$n.err | mariadb -h $REP_PRIV -uloader -p\$SB_PW cdc_bench 2>/srv/cdc/load\$n.err; echo "sbtest\$n rc=\$? secs=\$((\$(date +%s)-s))" >> /srv/cdc/load.done ) &
done
wait
echo ALLDONE >> /srv/cdc/load.done
EOL
"${SCP[@]}" "$A/load.sh" "ubuntu@$CLI:/srv/cdc/load.sh"
ssh_cli "rm -f /srv/cdc/load.done; chmod +x /srv/cdc/load.sh; nohup /srv/cdc/load.sh > /srv/cdc/load.out 2>&1 < /dev/null & echo started"
clog "snapshot load started on client"
