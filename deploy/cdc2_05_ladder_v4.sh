#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
RUN=${RUN:?RUN name required}
STEPS=${STEPS:?STEPS required}
DURATION=${DURATION:-360}
DRAIN_MAX=${DRAIN_MAX:-1200}
CHECK=${CHECK:-1}
OUT=$A/$RUN
mkdir -p "$OUT"
cp "$HERE/cdc_node_collect.sh" "$OUT/" 2>/dev/null
"${SCP[@]}" "$HERE/cdc_node_collect.sh" "ubuntu@$SRC:/srv/cdc/collect.sh"
"${SCP[@]}" "$HERE/cdc_node_collect.sh" "ubuntu@$REP:/srv/cdc/collect.sh"
cdc_status() { rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" | tr '\t' '='; }
cdc_val() { echo "$1" | awk -F= -v k="$2" 'tolower($1)==k{print $2}'; }
checksums() {
    local ip=$1 out=$2 par=$3
    "${SSH[@]}" "ubuntu@$ip" "rm -f /srv/cdc/sum*.out; seq 1 8 | xargs -P $par -I{} bash -c 'for c in 0 1 2 3 4 5 6 7 8 9; do sudo mariadb --quick -N -e \"SELECT id,k,c,pad FROM cdc_bench.sbtest{} WHERE id>\$((c*1000000)) AND id<=\$(((c+1)*1000000)) ORDER BY id\" 2>>/srv/cdc/sum{}.err; done | sha256sum | cut -c1-16 > /srv/cdc/sum{}.out'; for n in 1 2 3 4 5 6 7 8; do echo \"sbtest\$n \$(cat /srv/cdc/sum\$n.out)\"; done" > "$out"
}
restart_replica() {
    rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null 2>&1
    for i in $(seq 1 120); do [ "$(cdc_val "$(cdc_status)" duckdb_cdc_state)" = STOPPED ] && break; sleep 2; done
    ssh_rep "sudo systemctl restart mariadb" || return 1
    for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
    rsql "SET GLOBAL duckdb_cdc_enabled=ON"
    read -r HF2 HP2 <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
    local dl=$(( $(date +%s) + 1200 ))
    while [ "$(date +%s)" -lt "$dl" ]; do
        local st; st=$(cdc_status)
        if [ "$(cdc_val "$st" duckdb_cdc_applied_file)" = "$HF2" ] && [ $(( HP2 - $(cdc_val "$st" duckdb_cdc_applied_position) )) -le 200 ] && [ $(( HP2 - $(cdc_val "$st" duckdb_cdc_applied_position) )) -ge 0 ] && [ "$(cdc_val "$st" duckdb_cdc_pending_records)" = 0 ]; then return 0; fi
        sleep 5
    done
    return 1
}
start_collect() {
    local dir=$1
    for role in src rep; do
        local ip=$SRC r=source
        [ $role = rep ] && { ip=$REP; r=replica; }
        "${SSH[@]}" "ubuntu@$ip" "rm -rf /srv/cdc/col; mkdir -p /srv/cdc/col; nohup bash /srv/cdc/collect.sh /srv/cdc/col 10 $r > /srv/cdc/col/collect.out 2>&1 < /dev/null & echo \$! > /srv/cdc/col/collect.pid; sleep 1; echo started"
    done
}
stop_collect() {
    local dir=$1
    for role in src rep; do
        local ip=$SRC
        [ $role = rep ] && ip=$REP
        "${SSH[@]}" "ubuntu@$ip" 'ps -T -p $(pgrep -x mariadbd | head -1) -o tid=,comm=,pcpu= > /srv/cdc/col/threads_end.txt 2>&1; kill $(cat /srv/cdc/col/pids) $(cat /srv/cdc/col/collect.pid) 2>/dev/null; sleep 1; true'
        mkdir -p "$dir/$role"
        "${SCP[@]}" -r "ubuntu@$ip:/srv/cdc/col/." "$dir/$role/" >/dev/null 2>&1
    done
}
recycler() {
    local out=$1 lim=$2
    while :; do
        local rss; rss=$(ssh_rep "ps -o rss= -C mariadbd | head -1" 2>/dev/null | tr -d ' ')
        if [ -n "$rss" ] && [ $((rss / 1048576)) -ge "$lim" ]; then
            local t0; t0=$(date +%s)
            rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null 2>&1
            for i in $(seq 1 120); do [ "$(cdc_val "$(cdc_status)" duckdb_cdc_state)" = STOPPED ] && break; sleep 1; done
            local t1; t1=$(date +%s)
            rsql "SET GLOBAL duckdb_cdc_enabled=ON" >/dev/null 2>&1
            echo "$t0 stop_s=$((t1 - t0)) rss_gb_before=$((rss / 1048576))" >> "$out"
        fi
        sleep 5
    done
}
for R in $STEPS; do
    D=$OUT/rate_$R
    mkdir -p "$D"
    THREADS=$(( R / 100 )); [ $THREADS -lt 32 ] && THREADS=32; [ $THREADS -gt 512 ] && THREADS=512
    clog "[$RUN] step rate=$R threads=$THREADS duration=${DURATION}s: start; src root free $(ssh_src "df -h / | tail -1 | awk '{print \$4}'") rep root free $(ssh_rep "df -h / | tail -1 | awk '{print \$4}'") control $(df -h / | tail -1 | awk '{print $4}')"
    if [ "${RESTART:-1}" = 1 ]; then
        T_R=$(date +%s)
        restart_replica || { clog "[$RUN] replica restart/catch-up failed before rate=$R"; break; }
        clog "[$RUN] replica restarted and caught up in $(( $(date +%s) - T_R ))s, rss $(ssh_rep "echo \$(( \$(ps -o rss= -C mariadbd | head -1) / 1024 ))") MB"
    fi
    cdc_status > "$D/cdc_before.txt"
    ssql "SHOW MASTER STATUS" | awk '{print $1, $2}' > "$D/head_before.txt"
    start_collect "$D"
    RECPID=
    if [ -n "${RECYCLE_RSS_GB:-}" ]; then recycler "$D/recycles.txt" "$RECYCLE_RSS_GB" & RECPID=$!; fi
    T0=$(date +%s)
    ssh_cli "cd /srv/cdc && . ./client_env.sh && sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=8 --table-size=10000000 --threads=$THREADS --rate=$R --time=$DURATION --report-interval=10 --rand-seed=$R --rand-type=uniform --point-selects=0 --range-selects=off --index-updates=1 --non-index-updates=1 --delete-inserts=1 --mysql-ignore-errors=1213,1020,1205 run" > "$D/sysbench.out" 2>&1
    T1=$(date +%s)
    [ -n "$RECPID" ] && { kill $RECPID 2>/dev/null; wait $RECPID 2>/dev/null; }
    ssql "SHOW MASTER STATUS" | awk '{print $1, $2}' > "$D/head_end.txt"
    cdc_status > "$D/cdc_at_end.txt"
    clog "[$RUN] rate=$R sysbench done: $(grep -E 'transactions:|errors:|ignored errors|reconnects' "$D/sysbench.out" | tr -s ' ' | tr '\n' ' ') pending at end: $(cdc_val "$(cat "$D/cdc_at_end.txt")" duckdb_cdc_pending_records) lag: $(cdc_val "$(cat "$D/cdc_at_end.txt")" duckdb_cdc_apply_lag_seconds)"
    read -r HF HP < "$D/head_end.txt"
    DEADLINE=$(( $(date +%s) + DRAIN_MAX ))
    drained=0
    while [ "$(date +%s)" -lt "$DEADLINE" ]; do
        st=$(cdc_status)
        if [ "$(cdc_val "$st" duckdb_cdc_state)" = ERROR ]; then clog "[$RUN] CDC ERROR: $(cdc_val "$st" duckdb_cdc_error)"; echo "$st" > "$D/cdc_error.txt"; break; fi
        if [ "$(cdc_val "$st" duckdb_cdc_applied_file)" = "$HF" ] && [ $(( HP - $(cdc_val "$st" duckdb_cdc_applied_position) )) -le 200 ] && [ $(( HP - $(cdc_val "$st" duckdb_cdc_applied_position) )) -ge 0 ] && [ "$(cdc_val "$st" duckdb_cdc_pending_records)" = 0 ]; then drained=1; break; fi
        sleep 5
    done
    T2=$(date +%s)
    echo "sysbench_start=$T0 sysbench_end=$T1 drain_end=$T2 drain_seconds=$((T2-T1)) drained=$drained" > "$D/timing.txt"
    stop_collect "$D"
    cdc_status > "$D/cdc_after.txt"
    clog "[$RUN] rate=$R drained=$drained in $((T2-T1))s"
    if [ "$drained" = 1 ] && [ "$CHECK" = 1 ]; then
        checksums "$SRC" "$D/sum_src.txt" 4 & checksums "$REP" "$D/sum_rep.txt" 2 & wait
        if diff -q "$D/sum_src.txt" "$D/sum_rep.txt" >/dev/null; then clog "[$RUN] rate=$R tables match (sha256 of ordered full rows, 8 tables)"; echo MATCH > "$D/verdict_tables.txt"; else clog "[$RUN] rate=$R TABLES DIFFER"; echo DIFFER > "$D/verdict_tables.txt"; fi
    fi
    if [ "$drained" != 1 ]; then clog "[$RUN] rate=$R not drained, stopping ladder here"; break; fi
done
clog "[$RUN] ladder finished"
touch "$OUT/DONE"
