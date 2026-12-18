#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
. "$A/secrets.env"
read -r FILE POS < "$A/snapshot_position.txt"
EXTRA=${CDC_EXTRA:-}
cat > "$A/z90-duckdb-cdc.cnf" <<EOC
[mariadbd]
plugin-maturity=gamma
plugin-load-add=DUCKDB_CDC=ha_duckdb.so
duckdb-dml-in-batch=ON
duckdb-cdc-enabled=OFF
duckdb-cdc-source-host=cdc-src
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="$CDC_PW"
duckdb-cdc-source-tls-ca=/etc/mysql/tls/source-ca.pem
duckdb-cdc-server-id=112405
duckdb-cdc-database=cdc_bench
duckdb-cdc-stream=cdc-limits
duckdb-cdc-source-file=$FILE
duckdb-cdc-source-position=$POS
duckdb-cdc-spool-directory=/var/lib/mysql/duckdb_cdc
duckdb-cdc-spool-bytes=8589934592
duckdb-cdc-spool-group-timeout-ms=1000
duckdb-cdc-spool-group-bytes=33554432
duckdb-cdc-batch-timeout-ms=1000
duckdb-cdc-batch-bytes=33554432
$EXTRA
EOC
chmod 600 "$A/z90-duckdb-cdc.cnf"
"${SCP[@]}" "$A/z90-duckdb-cdc.cnf" "ubuntu@$REP:/srv/cdc/"
ssh_rep "set -e
sudo install -m 0640 -o root -g mysql /srv/cdc/z90-duckdb-cdc.cnf /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
sudo install -d -m 0700 -o mysql -g mysql /var/lib/mysql/duckdb_cdc
sudo systemctl restart mariadb
sudo mariadb -N -e \"SELECT @@plugin_maturity; SELECT PLUGIN_NAME,PLUGIN_STATUS,PLUGIN_MATURITY FROM information_schema.PLUGINS WHERE PLUGIN_NAME IN ('DUCKDB','DUCKDB_CDC'); SELECT @@global.duckdb_cdc_enabled; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error'\"" 2>&1 | tee -a "$A/enable.log"
