#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
. "$A/secrets.env"
T=$A/tls
if [ ! -f "$T/server-cert.pem" ]; then
    mkdir -p "$T" && cd "$T"
    openssl genrsa -out ca-key.pem 4096 2>/dev/null
    openssl req -x509 -new -nodes -key ca-key.pem -sha256 -days 30 -subj "/CN=cdc-limits-ca" -out ca.pem
    openssl genrsa -out server-key.pem 2048 2>/dev/null
    openssl req -new -key server-key.pem -subj "/CN=cdc-src" -out server.csr
    printf 'subjectAltName=DNS:cdc-src,IP:%s\n' "$SRC_PRIV" > san.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial -out server-cert.pem -days 30 -sha256 -extfile san.ext 2>/dev/null
    chmod 600 *.pem
    cd "$HERE"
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
sync-binlog=0
innodb-flush-log-at-trx-commit=2
innodb-buffer-pool-size=64G
innodb-log-file-size=8G
innodb-io-capacity=8000
innodb-io-capacity-max=16000
max-connections=1000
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
EOC
chmod 600 "$A"/source_users.sql "$A"/replica_users.sql
clog "source install"
"${SCP[@]}" "$A/source.cnf" "$A/source_users.sql" "ubuntu@$SRC:/srv/cdc/"
"${SCP[@]}" "$T/server-cert.pem" "$T/server-key.pem" "$T/ca.pem" "ubuntu@$SRC:/srv/cdc/"
ssh_src "set -e
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mariadb-server >/dev/null
sudo systemctl stop mariadb
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/cdc/ca.pem /srv/cdc/server-cert.pem /etc/mysql/tls/
sudo install -m 0640 -o root -g mysql /srv/cdc/server-key.pem /etc/mysql/tls/server-key.pem
sudo install -m 0644 /srv/cdc/source.cnf /etc/mysql/mariadb.conf.d/99-cdc-source.cnf
sudo systemctl start mariadb
sudo mariadb < /srv/cdc/source_users.sql
chmod 600 /srv/cdc/source_users.sql
mariadb --version; sudo mariadb -N -e \"SELECT @@version,@@log_bin,@@binlog_format,@@binlog_row_image,@@binlog_checksum,@@innodb_buffer_pool_size,@@have_ssl\"" > "$A/src_install.log" 2>&1 || { clog "source install failed"; tail -20 "$A/src_install.log"; exit 1; }
tail -2 "$A/src_install.log"
clog "replica install"
"${SCP[@]}" "$PKG_DIR"/*.deb "$PKG_DIR"/*.sha256 "$T/ca.pem" "$A/replica_users.sql" "ubuntu@$REP:/srv/cdc/"
ssh_rep "set -e
cd /srv/cdc && sha256sum -c *.sha256
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mariadb-server >/dev/null
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ./mariadb-plugin-duckdb-*.deb >/dev/null
sudo install -d -m 0755 /etc/mysql/tls
sudo install -m 0644 /srv/cdc/ca.pem /etc/mysql/tls/source-ca.pem
printf '[mariadbd]\nbind-address=0.0.0.0\ninnodb-buffer-pool-size=1G\nmax-connections=500\nskip-name-resolve\n' | sudo tee /etc/mysql/mariadb.conf.d/98-replica-base.cnf >/dev/null
sudo systemctl restart mariadb
sudo mariadb < /srv/cdc/replica_users.sql
chmod 600 /srv/cdc/replica_users.sql
dpkg -l | grep -E 'mariadb-server|mariadb-plugin-duckdb' | awk '{print \$2,\$3}'
sudo mariadb -N -e \"SELECT @@version; SELECT PLUGIN_NAME,PLUGIN_STATUS,PLUGIN_MATURITY FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%'\"" > "$A/rep_install.log" 2>&1 || { clog "replica install failed"; tail -20 "$A/rep_install.log"; exit 1; }
cat "$A/rep_install.log" | head -20
clog "db install done"
