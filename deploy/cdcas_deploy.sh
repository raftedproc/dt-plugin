#!/bin/bash
set -uo pipefail
STAND=${1:?as2|as3}
HERE=$(cd "$(dirname "$0")" && pwd)
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed
A=$AS/$STAND
mkdir -p "$A"
eval "$(python3 - "$AS/hosts_$STAND.json" <<'E'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('rep', 'REP'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}; {n}_PRIV={h[k]['private_ip']}")
E
)"
case $STAND in
  as2) SO_DIR=$AS/so_arm; BP=20G; REDO=4G; IOC=2000; IOCM=3000; FN=0; ENGINE=ha_duckdb.so ;;
  as3) SO_DIR=$AS/so_x86; BP=64G; REDO=8G; IOC=8000; IOCM=16000; FN=0; ENGINE=head_engine.so ;;
  *) echo bad stand; exit 2 ;;
esac
CDC_SO=duckdb_cdc.so
[ "$STAND" = as3 ] && CDC_SO=head_cdc.so
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 -o ConnectTimeout=15)
SCP=(scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
clog() { echo "$(date -u +%FT%TZ) $*" | tee -a "$A/deploy.log"; }
ssh_src() { "${SSH[@]}" -n "ubuntu@$SRC" "$1"; }
ssh_rep() { "${SSH[@]}" -n "ubuntu@$REP" "$1"; }
ssh_cli() { "${SSH[@]}" -n "ubuntu@$CLI" "$1"; }
ssql() { "${SSH[@]}" -n "ubuntu@$SRC" "sudo mariadb -N -e \"$1\""; }
rsql() { "${SSH[@]}" -n "ubuntu@$REP" "sudo mariadb -N -e \"$1\""; }
SEC=$A/secrets.env
if [ ! -f "$SEC" ]; then umask 077; printf 'SB_PW=%s\nCDC_PW=%s\n' "$(openssl rand -hex 12)" "$(openssl rand -hex 12)" > "$SEC"; fi
. "$SEC"

stage_tls_source() {
  T=$A/tls
  if [ ! -f "$T/server-cert.pem" ]; then
    mkdir -p "$T" && cd "$T"
    openssl genrsa -out ca-key.pem 4096 2>/dev/null
    openssl req -x509 -new -nodes -key ca-key.pem -sha256 -days 30 -subj "/CN=cdc-limits-ca" -out ca.pem
    openssl genrsa -out server-key.pem 2048 2>/dev/null
    openssl req -new -key server-key.pem -subj "/CN=cdc-src" -out server.csr
    printf 'subjectAltName=DNS:cdc-src,IP:%s\n' "$SRC_PRIV" > san.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial -out server-cert.pem -days 30 -sha256 -extfile san.ext 2>/dev/null
    chmod 600 *.pem; cd "$HERE"
  fi
  cat > "$A/source.cnf" <<EOC
[mariadbd]
bind-address=0.0.0.0
server-id=101
log-bin=/var/lib/mysql/source-bin
binlog-format=ROW
binlog-row-image=FULL
binlog-checksum=CRC32
max-binlog-size=1G
binlog-expire-logs-seconds=86400
binlog-space-limit=150G
binlog-commit-wait-count=16
binlog-commit-wait-usec=1000
sync-binlog=0
innodb-flush-log-at-trx-commit=2
innodb-buffer-pool-size=$BP
innodb-log-file-size=$REDO
innodb-io-capacity=$IOC
innodb-io-capacity-max=$IOCM
innodb-flush-neighbors=$FN
max-connections=5000
max-prepared-stmt-count=1000000
character-set-server=utf8mb4
skip-name-resolve
ssl-cert=/etc/mysql/tls/server-cert.pem
ssl-key=/etc/mysql/tls/server-key.pem
ssl-ca=/etc/mysql/tls/ca.pem
EOC
  cat > "$A/source_users.sql" <<EOC
CREATE DATABASE IF NOT EXISTS cdc_bench;
CREATE USER IF NOT EXISTS 'bench'@'%' IDENTIFIED BY '$SB_PW';
GRANT ALL ON cdc_bench.* TO 'bench'@'%';
GRANT BINLOG ADMIN ON *.* TO 'bench'@'%';
GRANT SELECT, RELOAD, LOCK TABLES, REPLICATION CLIENT, BINLOG MONITOR ON *.* TO 'bench'@'%';
CREATE USER IF NOT EXISTS 'duckdb_cdc'@'$REP_PRIV' IDENTIFIED VIA mysql_native_password USING PASSWORD('$CDC_PW') REQUIRE SSL;
GRANT REPLICATION SLAVE ON *.* TO 'duckdb_cdc'@'$REP_PRIV';
EOC
  cat > "$A/replica_users.sql" <<EOC
CREATE DATABASE IF NOT EXISTS cdc_bench;
CREATE USER IF NOT EXISTS 'loader'@'%' IDENTIFIED BY '$SB_PW';
GRANT ALL ON *.* TO 'loader'@'%';
CREATE USER IF NOT EXISTS 'app'@'%' IDENTIFIED BY '$SB_PW';
GRANT ALL ON cdc_bench.* TO 'app'@'%';
EOC
  chmod 600 "$A"/source_users.sql "$A"/replica_users.sql
  "${SSH[@]}" -n "ubuntu@$SRC" 'sudo mkdir -p /srv/as && sudo chown ubuntu:ubuntu /srv/as'
  "${SCP[@]}" "$A/source.cnf" "$A/source_users.sql" "$T/server-cert.pem" "$T/server-key.pem" "$T/ca.pem" "ubuntu@$SRC:/srv/as/"
  ssh_src "set -e
sudo systemctl stop mariadb 2>/dev/null || true
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/as/ca.pem /srv/as/server-cert.pem /etc/mysql/tls/
sudo install -m 0640 -o root -g mysql /srv/as/server-key.pem /etc/mysql/tls/server-key.pem
sudo install -m 0644 /srv/as/source.cnf /etc/mysql/mariadb.conf.d/99-cdc-source.cnf
sudo systemctl enable --now mariadb
sudo mariadb < /srv/as/source_users.sql
chmod 600 /srv/as/source_users.sql
sudo mariadb -N -e \"SELECT @@version,@@log_bin,@@binlog_row_image,@@binlog_checksum,@@innodb_buffer_pool_size,@@have_ssl\"" > "$A/src_install.log" 2>&1 || { clog "source install failed"; tail "$A/src_install.log"; exit 1; }
  tail -1 "$A/src_install.log" | tee -a "$A/deploy.log"
}

stage_replica() {
  "${SSH[@]}" -n "ubuntu@$REP" 'sudo mkdir -p /srv/as && sudo chown ubuntu:ubuntu /srv/as'
  "${SCP[@]}" "$SO_DIR/$ENGINE" "ubuntu@$REP:/srv/as/ha_duckdb.so"
  "${SCP[@]}" "$SO_DIR/$CDC_SO" "ubuntu@$REP:/srv/as/duckdb_cdc.so"
  "${SCP[@]}" ~/fancy-duckdb-engine/duckdb.cnf "$A/tls/ca.pem" "$A/replica_users.sql" "ubuntu@$REP:/srv/as/"
  ssh_rep "set -e
grep -q cdc-src /etc/hosts || echo '$SRC_PRIV cdc-src' | sudo tee -a /etc/hosts >/dev/null
sudo systemctl stop mariadb 2>/dev/null || true
sudo install -m 0644 /srv/as/ha_duckdb.so /srv/as/duckdb_cdc.so /usr/lib/mysql/plugin/
sudo install -m 0644 /srv/as/duckdb.cnf /etc/mysql/mariadb.conf.d/98-duckdb.cnf
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/as/ca.pem /etc/mysql/tls/source-ca.pem
printf '[mariadbd]\nbind-address=0.0.0.0\ninnodb-buffer-pool-size=1G\nmax-connections=500\nskip-name-resolve\nplugin-maturity=gamma\n' | sudo tee /etc/mysql/mariadb.conf.d/97-replica-base.cnf >/dev/null
sudo systemctl enable --now mariadb
sudo mariadb < /srv/as/replica_users.sql
sudo mariadb -N -e \"SELECT @@version; SELECT PLUGIN_NAME,PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%'\"" > "$A/rep_install.log" 2>&1 || { clog "replica install failed"; tail "$A/rep_install.log"; exit 1; }
  cat "$A/rep_install.log" | tee -a "$A/deploy.log"
}

stage_prepare() {
  cat > "$A/workload.lua" <<'EOL'
dofile('/usr/share/sysbench/oltp_read_write.lua')
local original = create_table
function create_table(drv, con, n)
  con:query('SET SESSION sql_log_bin=0')
  original(drv, con, n)
end
function sysbench.hooks.before_restart_event(errdesc)
  local code = errdesc.sql_errno
  if code ~= 1213 and code ~= 1020 and code ~= 1205 then
    error('Unexpected retry code ' .. tostring(code))
  end
  con:query('ROLLBACK')
end
EOL
  printf 'SRC_HOST=%s\nSB_PW=%s\nSB_TABLES=8\nSB_TABLE_SIZE=10000000\n' "$SRC_PRIV" "$SB_PW" > "$A/client_env.sh"
  chmod 600 "$A/client_env.sh"
  "${SSH[@]}" -n "ubuntu@$CLI" 'sudo mkdir -p /srv/as && sudo chown ubuntu:ubuntu /srv/as'
  "${SCP[@]}" "$A/workload.lua" "$A/client_env.sh" "ubuntu@$CLI:/srv/as/"
  clog "sysbench prepare 8 x 10M"
  ssh_cli "cd /srv/as && . ./client_env.sh && sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=\$SB_TABLES --table-size=\$SB_TABLE_SIZE --threads=16 --rand-seed=42299 prepare > prepare.out 2>&1" || { clog "prepare failed"; exit 1; }
  clog "prepare done"
}

stage_snapshot() {
  CNT=$(for n in 1 2 3 4 5 6 7 8; do ssql "SELECT COUNT(*) FROM cdc_bench.sbtest$n"; done | tr '\n' ' ')
  clog "source row counts: $CNT"
  POS=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
  sleep 5
  POS2=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
  [ "$POS" = "$POS2" ] || { clog "binlog moved: $POS -> $POS2"; exit 1; }
  echo "$POS" > "$A/snapshot_position.txt"
  clog "snapshot position $POS"
  for n in 1 2 3 4 5 6 7 8; do
    ddl=$(ssql "SHOW CREATE TABLE cdc_bench.sbtest$n" | sed -n 's/^sbtest[0-9]*\t//p' | sed 's/ENGINE=InnoDB/ENGINE=DuckDB/' | sed 's/\\n/ /g;s/\\t/ /g' | tr -d '`')
    [ -n "$ddl" ] || { clog "no DDL sbtest$n"; exit 1; }
    rsql "USE cdc_bench; $ddl" || { clog "create failed sbtest$n"; exit 1; }
  done
  cat > "$A/load.sh" <<EOL
#!/bin/bash
. /srv/as/client_env.sh
rm -f /srv/as/load.done
for n in 1 2 3 4 5 6 7 8; do
  ( s=\$(date +%s); mariadb-dump -h $SRC_PRIV -ubench -p\$SB_PW --skip-ssl --single-transaction --quick --no-create-info --skip-add-locks --skip-disable-keys cdc_bench sbtest\$n 2>/srv/as/dump\$n.err | mariadb -h $REP_PRIV -uloader -p\$SB_PW --skip-ssl cdc_bench 2>/srv/as/load\$n.err; echo "sbtest\$n rc=\$? secs=\$((\$(date +%s)-s))" >> /srv/as/load.done ) &
done
wait
echo ALLDONE >> /srv/as/load.done
EOL
  "${SCP[@]}" "$A/load.sh" "ubuntu@$CLI:/srv/as/load.sh"
  clog "snapshot load start"
  ssh_cli "chmod +x /srv/as/load.sh; /srv/as/load.sh > /srv/as/load.out 2>&1; cat /srv/as/load.done"
  ssh_cli "grep -c 'rc=0' /srv/as/load.done" | tee -a "$A/deploy.log"
  rsql "SELECT table_name, table_rows FROM information_schema.tables WHERE table_schema='cdc_bench'" | tee -a "$A/deploy.log"
}

stage_enable() {
  read -r FILE POS < "$A/snapshot_position.txt"
  cat > "$A/z90-duckdb-cdc.cnf" <<EOC
[mariadbd]
plugin-maturity=gamma
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so
duckdb-dml-in-batch=ON
duckdb-memory-limit=17179869184
duckdb-checkpoint-threshold=17179869184
duckdb-disabled-compression-methods=dict_fsst,fsst
duckdb-cdc-enabled=OFF
duckdb-cdc-source-host=cdc-src
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="$CDC_PW"
duckdb-cdc-source-tls-ca=/etc/mysql/tls/source-ca.pem
duckdb-cdc-server-id=112405
duckdb-cdc-database=cdc_bench
duckdb-cdc-stream=cdc-$STAND
duckdb-cdc-source-file=$FILE
duckdb-cdc-source-position=$POS
duckdb-cdc-spool-directory=/var/lib/mysql/duckdb_cdc
duckdb-cdc-spool-bytes=8589934592
duckdb-cdc-spool-group-timeout-ms=1000
duckdb-cdc-spool-group-bytes=33554432
duckdb-cdc-inject-workers=4
duckdb-cdc-apply-pipeline=ON
duckdb-cdc-apply-accumulate=ON
duckdb-cdc-native-decode=ON
duckdb-cdc-checkpoint-wal-bytes=268435456
duckdb-cdc-vacuum-swap=ON
duckdb-cdc-vacuum-every=4
duckdb-cdc-vacuum-online=${VAC_ONLINE:-ON}
duckdb-cdc-batch-bytes=33554432
duckdb-cdc-batch-timeout-ms=200
${CDC_EXTRA:-}
EOC
  chmod 600 "$A/z90-duckdb-cdc.cnf"
  "${SCP[@]}" "$A/z90-duckdb-cdc.cnf" "ubuntu@$REP:/srv/as/"
  ssh_rep "set -e
sudo install -m 0640 -o root -g mysql /srv/as/z90-duckdb-cdc.cnf /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
sudo install -d -m 0700 -o mysql -g mysql /var/lib/mysql/duckdb_cdc
sudo systemctl restart mariadb
sudo mariadb -N -e \"SELECT PLUGIN_NAME,PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME IN ('DUCKDB','DUCKDB_CDC'); SET GLOBAL duckdb_cdc_enabled=ON; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error'\"" 2>&1 | tee -a "$A/deploy.log"
}

for s in ${STAGES:-tls_source replica prepare snapshot enable}; do
  clog "stage $s"
  "stage_$s"
done
clog "deploy $STAND done"
echo DONE > "$A/DEPLOY.DONE"
