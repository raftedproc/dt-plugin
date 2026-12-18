#!/bin/bash
# local driver: cdcas_live.sh <stand> <label> <rate> <seconds> [threads] [qstreams]
set -uo pipefail
STAND=$1; LABEL=$2; RATE=$3; SECS=$4; THR=${5:-$(( RATE/100 < 32 ? 32 : (RATE/100 > 256 ? 256 : RATE/100) ))}; QS=${6:-0}
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed; A=$AS/$STAND; OUT=$A/runs/$LABEL; mkdir -p "$OUT"
eval "$(python3 - "$AS/hosts_$STAND.json" <<'P'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('rep', 'REP'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}; {n}_PRIV={h[k]['private_ip']}")
P
)"
. "$A/secrets.env"
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30)
for n in SRC REP CLI; do ip=${!n}; "${SSH[@]}" ubuntu@$ip "sudo pkill -x mpstat; sudo pkill -x iostat; sudo pkill -x vmstat" >/dev/null 2>&1; done
for ip in $SRC $REP $CLI; do scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$(dirname "$0")/cdcas_collect2.sh" ubuntu@$ip:/srv/as/; done
WARM=${WARM:-60}; TOTAL=$((SECS+30))
echo "$(date -u +%FT%TZ) $LABEL rate=$RATE thr=$THR secs=$SECS qs=$QS" | tee "$OUT/meta.txt"
for r in "src:$SRC" "rep:$REP" "cli:$CLI"; do role=${r%%:*}; ip=${r#*:}; "${SSH[@]}" ubuntu@$ip "rm -rf /srv/as/col_$LABEL; nohup bash /srv/as/cdcas_collect2.sh /srv/as/col_$LABEL $TOTAL $role >/dev/null 2>&1 &" ; done
if [ "$QS" -gt 0 ]; then
  for q in $(seq 1 $QS); do "${SSH[@]}" ubuntu@$CLI "nohup bash -c 'end=\$((\$(date +%s)+$SECS)); while [ \$(date +%s) -lt \$end ]; do s=\$(date +%s.%N); mariadb -h$REP_PRIV -uapp -p$SB_PW --skip-ssl -N -e \"SELECT k % 1000 AS b, COUNT(*), SUM(id), MAX(LENGTH(c)) FROM cdc_bench.sbtest\$((RANDOM%8+1)) GROUP BY b ORDER BY 2 DESC LIMIT 5\" >/dev/null 2>/srv/as/qerr_$LABEL.$q; echo \"Q \$(echo \"\$(date +%s.%N)-\$s\" | bc)\" >> /srv/as/q_$LABEL.$q; done' >/dev/null 2>&1 &"; done
fi
echo "load_start=$(date +%s.%N)" >> "$OUT/meta.txt"
if [ -n "${READER_AT:-}" ]; then
  "${SSH[@]}" ubuntu@$REP "nohup bash -c 'sleep $READER_AT; sudo mariadb -N -e \"START TRANSACTION WITH CONSISTENT SNAPSHOT; SELECT COUNT(*) FROM cdc_bench.sbtest1; SELECT SLEEP(${READER_SECS:-400}); SELECT COUNT(*) FROM cdc_bench.sbtest1; COMMIT\" > /srv/as/reader_$LABEL.txt 2>&1' >/dev/null 2>&1 &"
fi
PROCS=${PROCS:-1}
"${SSH[@]}" ubuntu@$CLI "cd /srv/as && . ./client_env.sh && export CDC_N=${CDC_N:-10} && ulimit -n 1048576; for p in \$(seq 1 $PROCS); do (sysbench ./${LUA:-rowupd.lua} --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-ssl=off --mysql-db=cdc_bench --tables=\$SB_TABLES --table-size=\$SB_TABLE_SIZE --auto-inc=off --point_selects=0 --simple_ranges=0 --sum_ranges=0 --order_ranges=0 --distinct_ranges=0 --mysql-ignore-errors=1213,1020,1205,1062 --threads=$((THR/PROCS)) --rate=$((RATE/PROCS)) --time=$SECS --report-interval=10 --percentile=95 --histogram=off --rand-seed=\$((\$(date +%s)%1000000+\$p)) run > /srv/as/sb_${LABEL}.\$p.txt 2>&1 &) ; done; sleep 2; while pgrep -x sysbench >/dev/null; do sleep 2; done; cat /srv/as/sb_${LABEL}.*.txt" > "$OUT/sysbench.txt" 2>&1
T1=$(date +%s.%N)
echo "load_end=$T1 load_secs=$SECS" >> "$OUT/meta.txt"
START=$(date +%s)
CU=0
for i in $(seq 1 600); do
  st=$("${SSH[@]}" ubuntu@$REP "sudo mariadb -N -e \"SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_pending_records','Duckdb_cdc_state')\"" 2>/dev/null | tr '\n\t' '  ')
  echo "$st" | grep -q 'pending_records 0' && { CU=$(( $(date +%s)-START )); break; }
  sleep 1
done
echo "catchup_s=$CU" >> "$OUT/meta.txt"
sleep 5
for r in "src:$SRC" "rep:$REP" "cli:$CLI"; do role=${r%%:*}; ip=${r#*:}; mkdir -p "$OUT/$role"; scp -q -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR ubuntu@$ip:/srv/as/col_$LABEL/* "$OUT/$role/" 2>/dev/null; done
if [ "$QS" -gt 0 ]; then for q in $(seq 1 $QS); do scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR ubuntu@$CLI:/srv/as/q_$LABEL.$q "$OUT/q.$q" 2>/dev/null; done; fi
grep -E 'transactions:|95th|avg:|ignored errors' "$OUT/sysbench.txt" | tee -a "$OUT/meta.txt"
