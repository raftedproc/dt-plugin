#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
SESSION=${SESSION:?SESSION name required}
SPEC=${SPEC:?SPEC file: NAME|ENGINE_SO|CDC_SO|EXTRA(; separated)|READER(none,snap)|KILLS|KILL_MINB}
RATE=${RATE:-25000}
DUR=${DUR:-210}
DRAIN_MAX=${DRAIN_MAX:-1500}
P=${PROCS:-4}
D=$A/ckl/$SESSION
mkdir -p "$D"
cp "$SPEC" "$D/spec.txt"
CONF=/etc/mysql/mariadb.conf.d
exec 9>>"$LOCK2"
clog "[ckl:$SESSION] waiting for cluster lock"
flock -x 9
clog "[ckl:$SESSION] got cluster lock"
st() { rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" | tr '\t' '='; }
sv() { echo "$1" | awk -F= -v k="$2" 'tolower($1)==k{print $2}'; }
stop_remote_pid() { "${SSH[@]}" -n "ubuntu@$REP" "p=\$(cat $1 2>/dev/null) && [ -n \"\$p\" ] && sudo kill -- -\$p 2>/dev/null; sudo rm -f $1; true"; }
cleanup() {
    stop_remote_pid /srv/cdc/ckl/sampler.pgid
    stop_remote_pid /srv/cdc/ckl/reader.pgid
    stop_remote_pid /srv/cdc/ckl/killer.pgid
    "${SSH[@]}" -n "ubuntu@$CLI" "p=\$(cat /srv/cdc/ckl_sb.pgid 2>/dev/null) && [ -n \"\$p\" ] && kill -- -\$p 2>/dev/null; rm -f /srv/cdc/ckl_sb.pgid; true"
}
trap 'cleanup; clog "[ckl:$SESSION] exit, released cluster lock"' EXIT
trap 'clog "[ckl:$SESSION] signal received"; exit 1' INT TERM HUP
"${SCP[@]}" "$HERE/cdc2_ckl_node2.sh" "ubuntu@$REP:/srv/cdc/ckl_node.sh" || exit 1
"${SCP[@]}" "$HERE/cdc2_killer_flush.sh" "ubuntu@$REP:/srv/cdc/ckl_killer.sh" || exit 1
ssql "SET GLOBAL max_prepared_stmt_count=1048576; SET GLOBAL max_connections=4000"
caught_up() {
    local dl=$(( $(date +%s) + $1 )) s ap
    read -r HF HP <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
    while [ "$(date +%s)" -lt "$dl" ]; do
        s=$(st)
        [ "$(sv "$s" duckdb_cdc_state)" = ERROR ] && { echo "$s" > "$2"; return 2; }
        ap=$(sv "$s" duckdb_cdc_applied_position)
        if [ "$(sv "$s" duckdb_cdc_applied_file)" = "$HF" ] && [ -n "$ap" ] && [ $((HP - ap)) -le 200 ] && [ $((HP - ap)) -ge 0 ] && [ "$(sv "$s" duckdb_cdc_pending_records)" = 0 ]; then return 0; fi
        sleep 2
    done
    return 1
}
while IFS='|' read -r NAME ENG CSO EXTRA READER KILLS MINB; do
    [ -z "$NAME" ] && continue
    case $NAME in \#*) continue ;; esac
    R=$D/$NAME
    mkdir -p "$R"
    "${SCP[@]}" "$ENG" "ubuntu@$REP:/srv/cdc/ckl_eng.so" < /dev/null || { clog "[ckl:$SESSION] $NAME scp failed"; continue; }
    "${SCP[@]}" "$CSO" "ubuntu@$REP:/srv/cdc/ckl_cdc.so" < /dev/null || { clog "[ckl:$SESSION] $NAME scp failed"; continue; }
    X=$(printf '[mariadbd]\nduckdb-checkpoint-threshold=17179869184\nduckdb_disabled_compression_methods=dict_fsst,fsst\nduckdb_cdc_checkpoint_wal_bytes=268435456\nduckdb_cdc_apply_pipeline=ON\nduckdb_cdc_inject_workers=4\nduckdb-cdc-batch-bytes=33554432\nduckdb-cdc-batch-timeout-ms=200\nduckdb_cdc_native_decode=ON\nduckdb_cdc_vacuum_swap=ON\nduckdb_cdc_vacuum_every=0\nduckdb_cdc_apply_accumulate=ON\nduckdb_allow_run_in_duckdb=ON\n%s\n' "$(echo "$EXTRA" | tr ';' '\n')")
    rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null 2>&1
    for i in $(seq 1 120); do [ "$(sv "$(st)" duckdb_cdc_state)" = STOPPED ] && break; sleep 1; done
    "${SSH[@]}" "ubuntu@$REP" "sudo systemctl stop mariadb; sudo tee $CONF/zzz-par.cnf >/dev/null; sudo install -m 0644 /srv/cdc/ckl_eng.so /usr/lib/mysql/plugin/ha_duckdb.so; sudo install -m 0644 /srv/cdc/ckl_cdc.so /usr/lib/mysql/plugin/duckdb_cdc.so; sudo sed -i 's/^plugin-load-add=DUCKDB_CDC=.*/plugin-load-add=DUCKDB_CDC=duckdb_cdc.so/' $CONF/z90-duckdb-cdc.cnf; sudo systemctl start mariadb; sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so | cut -c1-16 | tr '\n' ' '; sudo grep -h -v -i password $CONF/zzz-par.cnf $CONF/z90-duckdb-cdc.cnf" <<< "$X" > "$R/install.txt" 2>&1
    for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
    rsql "SET GLOBAL duckdb_cdc_enabled=ON"
    caught_up 1200 "$R/cdc_error_prep.txt"; rc=$?
    [ $rc = 0 ] || { clog "[ckl:$SESSION] $NAME did not catch up before the window (rc=$rc)"; break; }
    rsql "SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc%'" > "$R/variables.txt"
    st > "$R/cdc_before.txt"
    clog "[ckl:$SESSION] $NAME installed $(head -1 "$R/install.txt" | cut -c1-40), caught up; window ${DUR}s at ${RATE} tx/s reader=$READER kills=$KILLS"
    "${SSH[@]}" -n "ubuntu@$REP" "sudo rm -rf /srv/cdc/ckl; sudo mkdir -p /srv/cdc/ckl; (sudo setsid bash -c 'echo \$\$ > /srv/cdc/ckl/sampler.pgid; exec bash /srv/cdc/ckl_node.sh /srv/cdc/ckl' > /dev/null 2>&1 < /dev/null &)"
    sleep 3
    T0=$(date +%s)
    if [ "$READER" = snap ]; then
        "${SSH[@]}" -n "ubuntu@$REP" "(sudo setsid bash -c 'echo \$\$ > /srv/cdc/ckl/reader.pgid; echo start \$(date +%s.%N) > /srv/cdc/ckl/reader.out; mariadb -N -e \"BEGIN; SELECT COUNT(*) FROM cdc_bench.sbtest1; SELECT SLEEP(${READER_S:-$((DUR + 5))}); SELECT COUNT(*) FROM cdc_bench.sbtest1; COMMIT;\" >> /srv/cdc/ckl/reader.out 2>&1; echo end \$(date +%s.%N) >> /srv/cdc/ckl/reader.out' > /dev/null 2>&1 < /dev/null &)"
    fi
    if [ "$KILLS" -gt 0 ]; then
        "${SSH[@]}" -n "ubuntu@$REP" "(sudo setsid bash -c 'echo \$\$ > /srv/cdc/ckl/killer.pgid; exec bash /srv/cdc/ckl_killer.sh /srv/cdc/ckl/killout 10 $KILLS ${MINB:-1}' > /dev/null 2>&1 < /dev/null &)"
    fi
    PR=$(( RATE / P )); PT=$(( RATE / P / 50 )); [ $PT -lt 16 ] && PT=16
    ssh_cli "cd /srv/cdc && rm -f ckl_*.out && set -a && . ./client_env.sh && set +a && setsid -w bash -c 'echo \$\$ > /srv/cdc/ckl_sb.pgid; for i in \$(seq 1 $P); do sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=8 --table-size=10000000 --threads=$PT --rate=$PR --time=$DUR --report-interval=10 --rand-seed=\$((\$(date +%s%N) % 1000000000 + 7919 * i)) --rand-type=uniform --point-selects=0 --range-selects=off --index-updates=1 --non-index-updates=1 --delete-inserts=1 --mysql-ignore-errors=1213,1020,1205 run > /srv/cdc/ckl_\$i.out 2>&1 & done; wait'; rm -f /srv/cdc/ckl_sb.pgid; cat /srv/cdc/ckl_*.out" > "$R/sysbench.out" 2>&1
    T1=$(date +%s)
    awk '/transactions:/{gsub(/[()]/,"",$3); s+=$3; n++} END{printf "procs=%d source_tx_per_s=%.1f\n", n, s}' "$R/sysbench.out" > "$R/source_rate.txt"
    st > "$R/cdc_at_end.txt"
    if [ "$KILLS" -gt 0 ]; then
        for i in $(seq 1 300); do "${SSH[@]}" -n "ubuntu@$REP" "grep -q '^done' /srv/cdc/ckl/killout/kills.txt 2>/dev/null" && break; sleep 2; done
        stop_remote_pid /srv/cdc/ckl/killer.pgid
    fi
    for i in $(seq 1 60); do "${SSH[@]}" -n "ubuntu@$REP" "grep -q '^end' /srv/cdc/ckl/reader.out 2>/dev/null || [ ! -f /srv/cdc/ckl/reader.pgid ]" && break; sleep 2; done
    stop_remote_pid /srv/cdc/ckl/reader.pgid
    T1R=$(date +%s)
    caught_up "$DRAIN_MAX" "$R/cdc_error.txt"; drc=$?
    T2=$(date +%s)
    echo "window_start=$T0 window_end=$T1 reader_released=$T1R drain_end=$T2 drain_seconds=$((T2 - T1R)) drained_rc=$drc" > "$R/timing.txt"
    sleep 3
    stop_remote_pid /srv/cdc/ckl/sampler.pgid
    st > "$R/cdc_after.txt"
    "${SSH[@]}" -n "ubuntu@$REP" "sudo chown -R ubuntu /srv/cdc/ckl; sudo journalctl -u mariadb --since @$((T0 - 5)) --no-pager | grep -E 'checkpoint failed|ERROR|Warning' | grep -v 'Aborted connection' > /srv/cdc/ckl/journal.txt; sudo chown -R ubuntu /srv/cdc/ckl; sudo stat -c '%n %s' /var/lib/mysql/__duckdb.db /var/lib/mysql/__duckdb.db.wal > /srv/cdc/ckl/sizes_end.txt"
    "${SCP[@]}" -r "ubuntu@$REP:/srv/cdc/ckl/." "$R/" >/dev/null 2>&1 < /dev/null
    verdict=-
    if [ $drc = 0 ]; then
        for side in src rep; do
            ip=$SRC; par=4; [ $side = rep ] && { ip=$REP; par=2; }
            "${SSH[@]}" "ubuntu@$ip" "rm -f /srv/cdc/sum*.out; seq 1 8 | xargs -P $par -I{} bash -c 'for c in 0 1 2 3 4 5 6 7 8 9; do sudo mariadb --quick -N -e \"SELECT id,k,c,pad FROM cdc_bench.sbtest{} WHERE id>\$((c*1000000)) AND id<=\$(((c+1)*1000000)) ORDER BY id\" 2>>/srv/cdc/sum{}.err; done | sha256sum | cut -c1-16 > /srv/cdc/sum{}.out'; for n in 1 2 3 4 5 6 7 8; do echo \"sbtest\$n \$(cat /srv/cdc/sum\$n.out)\"; done" > "$R/sum_$side.txt" < /dev/null &
        done
        wait
        if diff -q "$R/sum_src.txt" "$R/sum_rep.txt" >/dev/null && [ "$(wc -l < "$R/sum_src.txt")" = 8 ] && ! grep -q ' $' "$R/sum_src.txt"; then verdict=MATCH; else verdict=DIFFER; fi
        for n in 1 2 3 4 5 6 7 8; do
            echo "sbtest$n rep $(rsql "SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_bench.sbtest$n" | tr '\t' ' ') src $(ssql "SELECT COUNT(*) FROM cdc_bench.sbtest$n")"
        done > "$R/counts.txt" 2>&1
        awk '{if ($3 != $4 || $3 != $6) bad++} END{print (bad ? "COUNT_MISMATCH" : "COUNT_OK")}' "$R/counts.txt" > "$R/counts_verdict.txt"
    fi
    echo "$verdict" > "$R/verdict.txt"
    line=$(python3 "$HERE/cdc2_ckl_analyze2.py" "$R" 2>&1 | tail -1)
    clog "[ckl:$SESSION] $NAME drained_rc=$drc tables=$verdict $(cat "$R/counts_verdict.txt" 2>/dev/null) :: $line"
done < "$D/spec.txt"
touch "$D/DONE"
