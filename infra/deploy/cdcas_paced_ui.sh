#!/bin/bash
# cdcas_paced.sh <stand> <label> <max_threads> <pace_tps> <qstreams> <fill_secs> <measure_secs>
STAND=$1; LABEL=$2; MT=$3; PACE=$4; QS=$5; FILL=$6; MEAS=$7
HERE=$(cd "$(dirname "$0")" && pwd)
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed; OUT=$AS/$STAND/runs/$LABEL; mkdir -p "$OUT"
eval "$(python3 - "$AS/hosts_$STAND.json" <<'P'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('rep', 'REP'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}; {n}_PRIV={h[k]['private_ip']}")
P
)"
. "$AS/$STAND/secrets.env"
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30)
"$HERE/cdcas_rep_set.sh" $STAND "duckdb_max_threads=$MT" "duckdb-cdc-spool-bytes=34359738368" > "$OUT/rep_set.out" 2>&1
"${SSH[@]}" ubuntu@$REP "sudo mariadb -N -e 'SET GLOBAL duckdb_cdc_apply_hold=ON; SET GLOBAL duckdb_cdc_reader_max_tps=0'"
"$HERE/cdcas_srconly_ui.sh" $STAND ${LABEL}_fill 8 1024 $FILL > "$OUT/fill.out" 2>&1
"${SSH[@]}" ubuntu@$REP "sudo mariadb -N -e 'SHOW GLOBAL STATUS WHERE Variable_name IN (\"Duckdb_cdc_pending_records\",\"Duckdb_cdc_pending_bytes\",\"Duckdb_cdc_state\")'" | tr '\n\t' '  ' > "$OUT/backlog_before.txt"
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$HERE/cdcas_collect2.sh" ubuntu@$REP:/srv/as/
"${SSH[@]}" ubuntu@$REP "rm -rf /srv/as/col_$LABEL; nohup bash /srv/as/cdcas_collect2.sh /srv/as/col_$LABEL $((MEAS+20)) rep >/dev/null 2>&1 &"
if [ "$QS" -gt 0 ]; then
  for q in $(seq 1 $QS); do "${SSH[@]}" ubuntu@$CLI "nohup bash -c 'end=\$((\$(date +%s)+$MEAS)); while [ \$(date +%s) -lt \$end ]; do s=\$(date +%s.%N); mariadb -h$REP_PRIV -uapp -p$SB_PW --skip-ssl cdc_bench -N -e \"SELECT k % 1000 AS b, COUNT(*), SUM(id), MAX(LENGTH(c)) FROM sbtest\$((RANDOM%8+1)) GROUP BY b ORDER BY 2 DESC LIMIT 5\" >/dev/null 2>/srv/as/qerr_$LABEL.$q; echo \"Q \$(echo \"\$(date +%s.%N)-\$s\" | bc)\" >> /srv/as/q_$LABEL.$q; done' >/dev/null 2>&1 &"; done
fi
echo "release=$(date +%s.%N) pace=$PACE mt=$MT qs=$QS" > "$OUT/meta.txt"
"${SSH[@]}" ubuntu@$REP "sudo mariadb -N -e 'SET GLOBAL duckdb_cdc_reader_max_tps=$PACE; SET GLOBAL duckdb_cdc_apply_hold=OFF'; for i in \$(seq 1 $MEAS); do echo \"\$(date +%s.%N) \$(sudo mariadb -N -e 'SHOW GLOBAL STATUS WHERE Variable_name IN (\"Duckdb_cdc_applied\",\"Duckdb_cdc_received\",\"Duckdb_cdc_pending_records\",\"Duckdb_cdc_state\")' | sort | tr '\\n\\t' '  ')\"; sleep 1; done" > "$OUT/samples.txt"
sleep 5
"${SSH[@]}" ubuntu@$CLI "cat /srv/as/q_$LABEL.* 2>/dev/null" > "$OUT/queries.txt"
"${SSH[@]}" ubuntu@$REP "mkdir -p /tmp/x; cd /srv && tar cf - col_$LABEL" 2>/dev/null | tar xf - -C "$OUT" 2>/dev/null
python3 - "$OUT" <<'P'
import sys,statistics as st
d=sys.argv[1]; rows=[]
for l in open(d+'/samples.txt'):
    p=l.split()
    if len(p)>=9:
        try: rows.append((float(p[0]),float(p[2]),float(p[4]),float(p[6]),p[8]))
        except Exception: pass
# order after sort: applied, pending_records, received, state
print("samples",len(rows))
if len(rows)>10:
    t0=rows[0][0]; a=rows[-1]; 
    print("applied rate over all samples (records/s)",round((rows[-1][1]-rows[0][1])/(rows[-1][0]-rows[0][0])))
    print("received rate", round((rows[-1][3]-rows[0][3])/(rows[-1][0]-rows[0][0])))
    print("pending first/last",rows[0][2],rows[-1][2])
    zero=0; cur=0; mx=0
    for i in range(1,len(rows)):
        if rows[i][1]==rows[i-1][1]: cur+=1; mx=max(mx,cur)
        else: cur=0
    print("longest no-progress samples",mx)
q=[float(l.split()[1]) for l in open(d+'/queries.txt') if l.startswith('Q')]
if q: print("queries",len(q),"mean",round(st.mean(q),2),"max",round(max(q),2))
P
