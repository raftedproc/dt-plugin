#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
CONF=/etc/mysql/mariadb.conf.d
exec 9>>"$LOCK2"
clog "[baseline] waiting for cluster lock"
flock -x 9
clog "[baseline] got cluster lock; restoring cdc-final ec5cbc48 + zzz-par_before_rowid.cnf"
st() { rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>/dev/null | tr '\t' '='; }
sv() { echo "$1" | awk -F= -v k="$2" 'tolower($1)==k{print $2}'; }
out=$(ssh_rep "sudo mariadb -N -e 'SET GLOBAL duckdb_cdc_enabled=OFF' 2>/dev/null; sleep 5; sudo systemctl stop mariadb; sudo install -m 0644 /srv/cdc/ha_duckdb_before_rowid.so /usr/lib/mysql/plugin/ha_duckdb.so; sudo rm -f /usr/lib/mysql/plugin/duckdb_cdc.so $CONF/zz-drain-extra.cnf $CONF/zz-dt.cnf /etc/systemd/system/mariadb.service.d/drain-env.conf; sudo install -m 0644 -o root -g root /srv/cdc/zzz-par_before_rowid.cnf $CONF/zzz-par.cnf; sudo sed -i 's/^plugin-load-add=DUCKDB_CDC=.*/plugin-load-add=DUCKDB_CDC=ha_duckdb.so/' $CONF/z90-duckdb-cdc.cnf; sudo systemctl daemon-reload; sudo systemctl start mariadb; for d in drain_orig dt_orig; do sudo rm -rf /srv/cdc/\$d; sudo mkdir -p /srv/cdc/\$d; sudo cp -a $CONF /srv/cdc/\$d/conf.d; sudo cp -a /usr/lib/mysql/plugin/ha_duckdb.so /srv/cdc/\$d/ha_duckdb.so; done; sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /srv/cdc/drain_orig/ha_duckdb.so | cut -c1-16 | tr '\n' ' '; ls $CONF | tr '\n' ' '; sudo diff -q /srv/cdc/zzz-par_before_rowid.cnf $CONF/zzz-par.cnf && echo zzz-par=baseline; ls /usr/lib/mysql/plugin/duckdb_cdc.so 2>&1 | tail -c 30" 2>&1)
clog "[baseline] installed: $(echo $out | tr '\n' ' ')"
for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
rsql "SET GLOBAL duckdb_cdc_enabled=ON"
ok=0
for i in $(seq 1 720); do
    read -r HF HP <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
    s=$(st)
    ap=$(sv "$s" duckdb_cdc_applied_position)
    if [ "$(sv "$s" duckdb_cdc_state)" = RUNNING ] && [ "$(sv "$s" duckdb_cdc_applied_file)" = "$HF" ] && [ -n "$ap" ] && [ $((HP - ap)) -le 200 ] && [ $((HP - ap)) -ge 0 ] && [ "$(sv "$s" duckdb_cdc_pending_records)" = 0 ]; then ok=1; break; fi
    [ "$(sv "$s" duckdb_cdc_state)" = ERROR ] && break
    sleep 5
done
clog "[baseline] state=$(sv "$s" duckdb_cdc_state) caught_up=$ok applied=$(sv "$s" duckdb_cdc_applied_file):$(sv "$s" duckdb_cdc_applied_position) head=$HF:$HP; drain_orig and dt_orig now hold this baseline; released cluster lock"
