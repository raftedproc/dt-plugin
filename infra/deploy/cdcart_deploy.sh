#!/bin/bash
set -uo pipefail
A=${A:-/home/ubuntu/bench-artifacts/cdc-limits/article_rerun}
HOSTS=${HOSTS:-/home/ubuntu/bench-artifacts/cdc-limits/apply_speed/hosts_as2.json}
SO_DIR=${SO_DIR:-$A/so}
eval "$(python3 - "$HOSTS" <<'E'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('rep', 'REP'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}; {n}_PRIV={h[k]['private_ip']}")
E
)"
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 -o ConnectTimeout=15)
SCP=(scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
clog() { echo "$(date -u +%FT%TZ) $*" | tee -a "$A/deploy.log"; }
ssh_src() { "${SSH[@]}" -n "ubuntu@$SRC" "$1"; }
ssh_rep() { "${SSH[@]}" -n "ubuntu@$REP" "$1"; }
ssh_cli() { "${SSH[@]}" -n "ubuntu@$CLI" "$1"; }
ssql() { "${SSH[@]}" -n "ubuntu@$SRC" "sudo mariadb -N -e \"$1\""; }
rsql() { "${SSH[@]}" -n "ubuntu@$REP" "sudo mariadb -N -e \"$1\""; }
SEC=$A/secrets.env
if [ ! -f "$SEC" ]; then umask 077; printf 'APP_PW=%s\nCDC_PW=%s\nMON_PW=%s\nBENCH_PW=%s\n' "$(openssl rand -hex 12)" "$(openssl rand -hex 12)" "$(openssl rand -hex 12)" "$(openssl rand -hex 12)" > "$SEC"; fi
. "$SEC"

stage_source() {
  T=$A/tls
  if [ ! -f "$T/server-cert.pem" ]; then
    mkdir -p "$T" && (cd "$T"
    openssl genrsa -out ca-key.pem 4096 2>/dev/null
    openssl req -x509 -new -nodes -key ca-key.pem -sha256 -days 30 -subj "/CN=cdc-art-ca" -out ca.pem
    openssl genrsa -out server-key.pem 2048 2>/dev/null
    openssl req -new -key server-key.pem -subj "/CN=cdc-src" -out server.csr
    printf 'subjectAltName=DNS:cdc-src,IP:%s\n' "$SRC_PRIV" > san.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial -out server-cert.pem -days 30 -sha256 -extfile san.ext 2>/dev/null
    chmod 600 *.pem)
  fi
  cat > "$A/source.cnf" <<EOC
[mysqld]
bind-address=0.0.0.0
server_id=1
log_bin=/var/lib/mysql/mariadb-bin
binlog_format=ROW
binlog_row_image=FULL
innodb_buffer_pool_size=6G
innodb_log_file_size=2G
performance_schema=ON
max_connections=5000
max_prepared_stmt_count=1000000
character-set-server=utf8mb4
collation-server=utf8mb4_general_ci
skip-name-resolve
ssl_ca=/etc/mysql/tls/ca.pem
ssl_cert=/etc/mysql/tls/server-cert.pem
ssl_key=/etc/mysql/tls/server-key.pem
EOC
  cat > "$A/source_users.sql" <<EOC
SET SESSION sql_log_bin=0;
CREATE DATABASE IF NOT EXISTS sbtest;
CREATE USER IF NOT EXISTS app@'%' IDENTIFIED BY '$APP_PW'; GRANT ALL ON sbtest.* TO app@'%';
CREATE USER IF NOT EXISTS monitor@'%' IDENTIFIED BY '$MON_PW'; GRANT USAGE, REPLICATION CLIENT ON *.* TO monitor@'%';
CREATE USER IF NOT EXISTS bench@'%' IDENTIFIED BY '$BENCH_PW'; GRANT ALL ON *.* TO bench@'%';
CREATE USER IF NOT EXISTS 'duckdb_cdc'@'$REP_PRIV' IDENTIFIED VIA mysql_native_password USING PASSWORD('$CDC_PW') REQUIRE SSL;
GRANT REPLICATION SLAVE ON *.* TO 'duckdb_cdc'@'$REP_PRIV';
EOC
  chmod 600 "$A/source_users.sql"
  "${SCP[@]}" "$A/source.cnf" "$A/source_users.sql" "$T/server-cert.pem" "$T/server-key.pem" "$T/ca.pem" "ubuntu@$SRC:/srv/as/"
  ssh_src "set -e
sudo systemctl stop mariadb 2>/dev/null || true
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/as/ca.pem /srv/as/server-cert.pem /etc/mysql/tls/
sudo install -m 0640 -o root -g mysql /srv/as/server-key.pem /etc/mysql/tls/server-key.pem
sudo install -m 0644 /srv/as/source.cnf /etc/mysql/mariadb.conf.d/90-bench.cnf
sudo systemctl enable --now mariadb
sudo mariadb < /srv/as/source_users.sql
rm -f /srv/as/source_users.sql
sudo mariadb -N -e \"SELECT @@version,@@log_bin,@@binlog_format,@@binlog_row_image,@@binlog_checksum,@@innodb_buffer_pool_size,@@innodb_log_file_size,@@innodb_flush_log_at_trx_commit,@@sync_binlog,@@have_ssl\"" > "$A/src_install.log" 2>&1 || { clog "source install failed"; tail "$A/src_install.log"; exit 1; }
  tail -1 "$A/src_install.log" | tee -a "$A/deploy.log"
}

stage_replica() {
  cat > "$A/replica_users.sql" <<EOC
CREATE DATABASE IF NOT EXISTS sbtest;
CREATE USER IF NOT EXISTS loader@'%' IDENTIFIED BY '$BENCH_PW'; GRANT ALL ON *.* TO loader@'%';
CREATE USER IF NOT EXISTS app@'%' IDENTIFIED BY '$APP_PW'; GRANT SELECT ON sbtest.* TO app@'%';
CREATE USER IF NOT EXISTS monitor@'%' IDENTIFIED BY '$MON_PW'; GRANT USAGE, REPLICATION CLIENT, SLAVE MONITOR ON *.* TO monitor@'%';
EOC
  chmod 600 "$A/replica_users.sql"
  "${SCP[@]}" "$SO_DIR/ha_duckdb.so" "$SO_DIR/duckdb_cdc.so" ~/fancy-duckdb-engine/duckdb.cnf "$A/tls/ca.pem" "$A/replica_users.sql" "ubuntu@$REP:/srv/as/"
  ssh_rep "set -e
grep -q cdc-src /etc/hosts || echo '$SRC_PRIV cdc-src' | sudo tee -a /etc/hosts >/dev/null
sudo systemctl stop mariadb 2>/dev/null || true
sudo install -m 0644 /srv/as/ha_duckdb.so /srv/as/duckdb_cdc.so /usr/lib/mysql/plugin/
sudo install -m 0644 /srv/as/duckdb.cnf /etc/mysql/mariadb.conf.d/98-duckdb.cnf
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/as/ca.pem /etc/mysql/tls/source-ca.pem
printf '[mysqld]\nbind-address=0.0.0.0\nserver_id=3\ninnodb_buffer_pool_size=2G\ncharacter-set-server=utf8mb4\ncollation-server=utf8mb4_general_ci\nmax_connections=1000\nskip-name-resolve\nplugin-maturity=gamma\n' | sudo tee /etc/mysql/mariadb.conf.d/90-bench.cnf >/dev/null
sudo systemctl enable --now mariadb
sudo mariadb < /srv/as/replica_users.sql
rm -f /srv/as/replica_users.sql
sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so
sudo mariadb -N -e \"SELECT @@version; SELECT PLUGIN_NAME,PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%'\"" > "$A/rep_install.log" 2>&1 || { clog "replica install failed"; tail "$A/rep_install.log"; exit 1; }
  cat "$A/rep_install.log" | tee -a "$A/deploy.log"
}

stage_client() {
  printf 'APP_PW=%s\nMON_PW=%s\nBENCH_PW=%s\nSRC_ADDR=%s\nREP_ADDR=%s\n' "$APP_PW" "$MON_PW" "$BENCH_PW" "$SRC_PRIV" "$REP_PRIV" > "$A/client.env"
  chmod 600 "$A/client.env"
  ssh_cli "mkdir -p ~/bench ~/results"
  "${SCP[@]}" "$A/client.env" "ubuntu@$CLI:bench/env"
  "${SCP[@]}" "$A"/scripts/run.sh "$A"/scripts/lag.sh "$A"/scripts/collect.sh "ubuntu@$CLI:bench/"
  ssh_cli "set -e
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bc mariadb-client >/dev/null
cd /tmp && curl -fsSLO https://github.com/sysown/proxysql/releases/download/v3.1.12/proxysql_3.1.12-ubuntu24_arm64.deb
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ./proxysql_3.1.12-ubuntu24_arm64.deb >/dev/null
sudo systemctl start proxysql
sleep 3
. ~/bench/env
mysql -h127.0.0.1 -P6032 -uadmin -padmin -e \"
UPDATE global_variables SET variable_value='monitor' WHERE variable_name='mysql-monitor_username';
UPDATE global_variables SET variable_value='\$MON_PW' WHERE variable_name='mysql-monitor_password';
UPDATE global_variables SET variable_value='false' WHERE variable_name='mysql-have_ssl';
LOAD MYSQL VARIABLES TO RUNTIME; SAVE MYSQL VARIABLES TO DISK;
DELETE FROM mysql_servers;
INSERT INTO mysql_servers (hostgroup_id, hostname, port, max_connections, comment) VALUES (10,'\$SRC_ADDR',3306,4000,'mariadb'), (30,'\$REP_ADDR',3306,4000,'duckdb-replica');
LOAD MYSQL SERVERS TO RUNTIME; SAVE MYSQL SERVERS TO DISK;
DELETE FROM mysql_users;
INSERT INTO mysql_users (username, password, default_hostgroup, transaction_persistent) VALUES ('app','\$APP_PW',10,1);
LOAD MYSQL USERS TO RUNTIME; SAVE MYSQL USERS TO DISK;\"
mysql -h127.0.0.1 -P6033 -uapp -p\$APP_PW -N -e 'select @@hostname, @@version'
proxysql --version | head -1" 2>&1 | tee -a "$A/deploy.log"
}

stage_prepare() {
  clog "sysbench prepare 8 x 10M on source"
  ssh_cli ". ~/bench/env; sysbench oltp_read_write --db-driver=mysql --mysql-host=\$SRC_ADDR --mysql-user=bench --mysql-password=\$BENCH_PW --mysql-db=sbtest --auto-inc=off --tables=8 --table-size=10000000 --threads=8 prepare > ~/prepare.out 2>&1" || { clog "prepare failed"; exit 1; }
  clog "prepare done"
}

stage_snapshot() {
  POS=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
  sleep 5
  POS2=$(ssql "SHOW MASTER STATUS" | awk '{print $1, $2}')
  [ "$POS" = "$POS2" ] || { clog "binlog moved: $POS -> $POS2"; exit 1; }
  echo "$POS" > "$A/snapshot_position.txt"
  clog "snapshot position $POS"
  for n in 1 2 3 4 5 6 7 8; do
    rsql "USE sbtest; DROP TABLE IF EXISTS sbtest$n; CREATE TABLE sbtest$n (id INT NOT NULL, k INT NOT NULL DEFAULT 0, c CHAR(120) NOT NULL DEFAULT '', pad CHAR(60) NOT NULL DEFAULT '', PRIMARY KEY (id), KEY k_$n (k)) ENGINE=DuckDB" || { clog "create failed sbtest$n"; exit 1; }
  done
  cat > "$A/load.sh" <<'EOL'
#!/bin/bash
. ~/bench/env
rm -f ~/load.done
for n in 1 2 3 4 5 6 7 8; do
  ( s=$(date +%s); mariadb-dump -h $SRC_ADDR -ubench -p$BENCH_PW --skip-ssl --single-transaction --quick --no-create-info --skip-add-locks --skip-disable-keys --skip-triggers sbtest sbtest$n 2>~/dump$n.err | mariadb -h $REP_ADDR -uloader -p$BENCH_PW --skip-ssl sbtest 2>~/load$n.err; echo "sbtest$n rc=$? secs=$(($(date +%s)-s))" >> ~/load.done ) &
done
wait
echo ALLDONE >> ~/load.done
EOL
  "${SCP[@]}" "$A/load.sh" "ubuntu@$CLI:bench/load.sh"
  clog "snapshot load start"
  ssh_cli "bash ~/bench/load.sh > ~/load.out 2>&1; cat ~/load.done" | tee -a "$A/deploy.log"
  for n in 1 2 3 4 5 6 7 8; do echo "sbtest$n src=$(ssql "SELECT COUNT(*) FROM sbtest.sbtest$n") rep=$(rsql "SELECT COUNT(*) FROM sbtest.sbtest$n")"; done | tee -a "$A/deploy.log"
}

stage_enable() {
  read -r FILE POS < "$A/snapshot_position.txt"
  cat > "$A/z90-duckdb-cdc.cnf" <<EOC
[mariadbd]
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
duckdb-cdc-database=sbtest
duckdb-cdc-stream=cdc-art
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
duckdb-cdc-vacuum-online=ON
duckdb-cdc-batch-bytes=33554432
duckdb-cdc-batch-timeout-ms=200
EOC
  chmod 600 "$A/z90-duckdb-cdc.cnf"
  "${SCP[@]}" "$A/z90-duckdb-cdc.cnf" "ubuntu@$REP:/srv/as/"
  ssh_rep "set -e
sudo install -m 0640 -o root -g mysql /srv/as/z90-duckdb-cdc.cnf /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
rm -f /srv/as/z90-duckdb-cdc.cnf
sudo install -d -m 0700 -o mysql -g mysql /var/lib/mysql/duckdb_cdc
sudo systemctl restart mariadb
sudo mariadb -N -e \"SELECT PLUGIN_NAME,PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME IN ('DUCKDB','DUCKDB_CDC'); SET GLOBAL duckdb_cdc_enabled=ON\"
sleep 10
sudo mariadb -N -e \"SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_applied'\"" 2>&1 | tee -a "$A/deploy.log"
}

for s in ${STAGES:-source replica client prepare snapshot enable}; do
  clog "stage $s"
  "stage_$s"
done
clog "deploy done"
