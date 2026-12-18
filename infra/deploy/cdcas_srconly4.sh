#!/bin/bash
# cdcas_srconly.sh <stand> <label> <procs> <threads_total> <secs> [perf]   open-loop (rate 0) source-only probe
DB=${DB:-cdc_bench}; TBL=${TBL:-8}; TSZ=${TSZ:-10000000}
STAND=$1; LABEL=$2; PROCS=$3; THR=$4; SECS=$5; PERF=${6:-}
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed; OUT=$AS/$STAND/runs/$LABEL; mkdir -p "$OUT"
eval "$(python3 - "$AS/hosts_$STAND.json" <<'P'
import json, sys
h = json.load(open(sys.argv[1]))
for k, n in (('src', 'SRC'), ('cli', 'CLI')):
    print(f"{n}={h[k]['public_ip']}")
P
)"
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30)
ST="SHOW GLOBAL STATUS WHERE Variable_name REGEXP '^(Innodb_row_lock_waits|Innodb_row_lock_time|Innodb_log_waits|Innodb_os_log_fsyncs|Innodb_data_writes|Innodb_buffer_pool_wait_free|Binlog_commits|Binlog_group_commits|Binlog_group_commit_trigger_count|Binlog_group_commit_trigger_timeout|Binlog_group_commit_trigger_lock_wait|Handler_commit|Com_commit|Questions|Threads_running|Threadpool_threads|Threadpool_idle_threads|Created_tmp_tables|Innodb_log_write_requests|Innodb_pages_written|Innodb_buffer_pool_pages_dirty|Innodb_checkpoint_age|Innodb_lsn_current)\$'"
"${SSH[@]}" ubuntu@$SRC "sudo mariadb -N -e \"$ST\"" > "$OUT/status_before.txt"
"${SSH[@]}" ubuntu@$SRC "sudo pkill -x mpstat; nohup mpstat -P ALL 1 $((SECS+10)) > /srv/as/mp_$LABEL.txt 2>&1 & nohup pidstat -t -p \$(pgrep -x mariadbd) 1 $((SECS+10)) > /srv/as/pt_$LABEL.txt 2>&1 &" >/dev/null 2>&1
"${SSH[@]}" ubuntu@$CLI "sudo pkill -x mpstat; nohup mpstat 1 $((SECS+10)) > /srv/as/cmp_$LABEL.txt 2>&1 &" >/dev/null 2>&1
if [ -n "$PERF" ]; then
  "${SSH[@]}" ubuntu@$SRC "nohup bash -c 'sleep 40; sudo perf record -F 99 --call-graph dwarf,8192 -p \$(pgrep -x mariadbd) -o /srv/as/perf_$LABEL.data -- sleep 30 >/srv/as/perf_$LABEL.log 2>&1; sudo perf report -i /srv/as/perf_$LABEL.data --no-children --sort symbol --stdio 2>/dev/null | head -n 80 > /srv/as/perf_$LABEL.txt; sudo perf report -i /srv/as/perf_$LABEL.data --no-children --sort symbol --stdio -S native_queued_spin_lock_slowpath -G 2>/dev/null | head -n 150 > /srv/as/perfcg_$LABEL.txt' >/dev/null 2>&1 &"
fi
. "$AS/$STAND/secrets.env"
echo "load_start=$(date +%s.%N) procs=$PROCS thr=$THR secs=$SECS" > "$OUT/meta.txt"
"${SSH[@]}" ubuntu@$CLI "cd /srv/as && . ./client_env.sh && export CDC_N=${CDC_N:-10} && ulimit -n 1048576; for p in \$(seq 1 $PROCS); do (sysbench ./${LUA:-workload.lua} --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-ssl=off --mysql-db=${DB} --tables=${TBL} --table-size=${TSZ} --auto-inc=off --point_selects=0 --simple_ranges=0 --sum_ranges=0 --order_ranges=0 --distinct_ranges=0 --mysql-ignore-errors=1213,1020,1205,1062 --threads=$((THR/PROCS)) --rate=0 --time=$SECS --report-interval=10 --percentile=95 --histogram=off --rand-seed=\$((\$(date +%s)%1000000+\$p)) run > /srv/as/sbo_${LABEL}.\$p.txt 2>&1 &) ; done; sleep 2; while pgrep -x sysbench >/dev/null; do sleep 2; done; cat /srv/as/sbo_${LABEL}.*.txt" > "$OUT/sysbench.txt" 2>&1
echo "load_end=$(date +%s.%N)" >> "$OUT/meta.txt"
sleep 12
"${SSH[@]}" ubuntu@$SRC "sudo mariadb -N -e \"$ST\"" > "$OUT/status_after.txt"
for f in mp_$LABEL.txt pt_$LABEL.txt perf_$LABEL.txt perfcg_$LABEL.txt; do scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR ubuntu@$SRC:/srv/as/$f "$OUT/" 2>/dev/null; done
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR ubuntu@$CLI:"/srv/as/cmp_$LABEL.txt" "$OUT/" 2>/dev/null
python3 - "$OUT" <<'P'
import sys,re,glob
d=sys.argv[1]; tot=0; lat=[]
for l in open(d+'/sysbench.txt'):
    m=re.search(r'transactions:\s+\d+ \(([\d.]+) per sec',l)
    if m: tot+=float(m.group(1))
    m=re.match(r'\s+avg:\s+([\d.]+)',l)
    if m: lat.append(float(m.group(1)))
b={};a={}
for f,t in (('status_before.txt',b),('status_after.txt',a)):
    for l in open(d+'/'+f):
        p=l.split()
        if len(p)==2:
            try: t[p[0]]=float(p[1])
            except: pass
print("tps_total(avg over run incl. ramp)",round(tot),"avg_lat_ms",round(sum(lat)/max(1,len(lat)),2))
print({k:round(a[k]-b.get(k,0)) for k in sorted(a)})
P
