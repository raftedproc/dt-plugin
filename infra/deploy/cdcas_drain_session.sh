#!/bin/bash
# cdcas_drain_session.sh <stand> <label> <N tx> <runs> [extra cnf lines ';'-separated]
set -uo pipefail
STAND=$1; LABEL=$2; N=$3; RUNS=$4; EXTRA=${5:-}
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed; A=$AS/$STAND; OUT=$A/drain/$LABEL; mkdir -p "$OUT"
D=$(cd "$(dirname "$0")" && pwd)
eval "$(python3 - "$AS/hosts_$STAND.json" <<'P'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('rep', 'REP'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}; {n}_PRIV={h[k]['private_ip']}")
P
)"
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30)
rq() { "${SSH[@]}" -n ubuntu@$REP "sudo mariadb -N -e \"$1\""; }
rst() { rq "SHOW GLOBAL STATUS LIKE '$1'" | awk '{print $2}'; }
log() { echo "$(date -u +%T) $*" | tee -a "$OUT/session.log"; }
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$D/cdcas_drain_node.py" ubuntu@$REP:/srv/as/
if [ -z "${TRX_REUSE:-}" ]; then
log "catch up"
for i in $(seq 1 600); do [ "$(rst Duckdb_cdc_pending_records)" = 0 ] && break; sleep 2; done
APPLIED=$(rst Duckdb_cdc_applied); TARGET=$((APPLIED+N))
log "applied $APPLIED, writing $N tx with apply held"
rq "SET GLOBAL duckdb_cdc_apply_hold=ON"
. "$A/secrets.env"
"${SSH[@]}" ubuntu@$CLI "cd /srv/as && . ./client_env.sh && ulimit -n 1048576; sysbench ./workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-ssl=off --mysql-db=cdc_bench --tables=\$SB_TABLES --table-size=\$SB_TABLE_SIZE --auto-inc=off --point_selects=0 --simple_ranges=0 --sum_ranges=0 --order_ranges=0 --distinct_ranges=0 --mysql-ignore-errors=1213,1020,1205,1062 --threads=128 --events=$N --time=0 --rand-seed=\$(date +%s) run" > "$OUT/sysbench_fill.txt" 2>&1
grep -E 'transactions:' "$OUT/sysbench_fill.txt" | tee -a "$OUT/session.log"
TRX=$(grep -E 'transactions:' "$OUT/sysbench_fill.txt" | awk '{print $2}'); TARGET=$((APPLIED+TRX))
for i in $(seq 1 1800); do r=$(rst Duckdb_cdc_received); [ "${r:-0}" -ge "$TARGET" ] && break; sleep 2; done
log "received $(rst Duckdb_cdc_received) target $TARGET"
rq "SET GLOBAL duckdb_cdc_enabled=OFF"
"${SSH[@]}" -n ubuntu@$REP "sudo systemctl stop mariadb; sudo rm -rf /srv/as/drain_snap; sudo mkdir -p /srv/as/drain_snap; sudo cp -a /var/lib/mysql /srv/as/drain_snap/mysql; sudo rm -f /etc/mysql/mariadb.conf.d/z95-drain.cnf; df -h /srv/as | tail -1"
SRC_HEAD=$("${SSH[@]}" -n ubuntu@$SRC "sudo mariadb -N -e 'SHOW MASTER STATUS'" | awk '{print $1,$2}')
log "snapshot taken, source head $SRC_HEAD"
echo "$TRX" > "$OUT/trx.txt"
else
TRX=$TRX_REUSE; TARGET=$TRX; log "reusing snapshot with $TRX tx"
fi
EXTRA_ARGS=(); IFS=';' read -ra EXTRA_ARGS <<< "$EXTRA"
for r in $(seq 1 $RUNS); do
  "${SSH[@]}" ubuntu@$REP "python3 /srv/as/cdcas_drain_node.py ${LABEL}_r$r $TRX ${EXTRA_ARGS[*]@Q}" >> "$OUT/runs.jsonl" 2>"$OUT/node_$r.err"
  tail -n 1 "$OUT/runs.jsonl" | tee -a "$OUT/session.log"
done
"${SSH[@]}" -n ubuntu@$REP "sudo rm -f /etc/mysql/mariadb.conf.d/z95-drain.cnf; sudo systemctl restart mariadb; sudo mariadb -N -e 'SET GLOBAL duckdb_cdc_apply_hold=OFF'" >/dev/null 2>&1
log "session done"
