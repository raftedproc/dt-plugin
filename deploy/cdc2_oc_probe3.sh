#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
NAME=${NAME:?}
ENG=${ENG:?}
CSO=${CSO:?}
OUT=${OUT:?}
FRAG=${FRAG:-"1 2"}
NEED=${NEED:-2}
DMAX=${DMAX:-420}
RATE=${RATE:-5000}
GATE=${GATE:-0}
SKIPFRAG=${SKIPFRAG:-0}
EXTRA='duckdb-checkpoint-threshold=17179869184;duckdb_disabled_compression_methods=dict_fsst,fsst;duckdb_cdc_apply_pipeline=ON;duckdb_cdc_inject_workers=4;duckdb-cdc-batch-bytes=33554432;duckdb-cdc-batch-timeout-ms=200;duckdb_cdc_native_decode=ON;duckdb_cdc_vacuum_swap=ON;duckdb_cdc_apply_accumulate=ON;duckdb_cdc_checkpoint_wal_bytes=33554432;duckdb_cdc_vacuum_every=2;duckdb_cdc_vacuum_min_dead_percent=1;duckdb_cdc_vacuum_online=ON;duckdb_allow_run_in_duckdb=ON'
CONF=/etc/mysql/mariadb.conf.d
R=$OUT/$NAME
mkdir -p "$R"
exec 9>>"$LOCK2"
clog "[probe:$NAME] waiting for cluster lock"
flock -x 9
clog "[probe:$NAME] got cluster lock"
st() { rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" | tr '\t' '='; }
sv() { echo "$1" | awk -F= -v k="$2" 'tolower($1)==k{print $2}'; }
stop_remote_pid() { "${SSH[@]}" -n "ubuntu@$REP" "p=\$(cat $1 2>/dev/null) && [ -n \"\$p\" ] && sudo kill -- -\$p 2>/dev/null; sudo rm -f $1; true"; }
cleanup() {
    stop_remote_pid /srv/cdc/ckl/sampler.pgid
    stop_remote_pid /srv/cdc/ckl/reader.pgid
    "${SSH[@]}" -n "ubuntu@$CLI" "p=\$(cat /srv/cdc/ckl_sb.pgid 2>/dev/null) && [ -n \"\$p\" ] && kill -- -\$p 2>/dev/null; rm -f /srv/cdc/ckl_sb.pgid; true"
}
trap 'cleanup; clog "[probe:$NAME] exit, released cluster lock"' EXIT
trap 'clog "[probe:$NAME] signal"; exit 1' INT TERM HUP
caught_up() {
    local dl=$(( $(date +%s) + $1 )) s ap
    read -r HF HP <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
    while [ "$(date +%s)" -lt "$dl" ]; do
        s=$(st)
        [ "$(sv "$s" duckdb_cdc_state)" = ERROR ] && return 2
        ap=$(sv "$s" duckdb_cdc_applied_position)
        if [ "$(sv "$s" duckdb_cdc_applied_file)" = "$HF" ] && [ -n "$ap" ] && [ $((HP - ap)) -le 200 ] && [ $((HP - ap)) -ge 0 ] && [ "$(sv "$s" duckdb_cdc_pending_records)" = 0 ]; then return 0; fi
        sleep 2
    done
    return 1
}
"${SCP[@]}" "$HERE/cdc2_oc_node.sh" "ubuntu@$REP:/srv/cdc/ckl_node.sh" || exit 1
"${SCP[@]}" "$ENG" "ubuntu@$REP:/srv/cdc/ckl_eng.so" || exit 1
"${SCP[@]}" "$CSO" "ubuntu@$REP:/srv/cdc/ckl_cdc.so" || exit 1
ssql "SET GLOBAL max_prepared_stmt_count=1048576; SET GLOBAL max_connections=4000"
X=$(printf '[mariadbd]\nduckdb-checkpoint-threshold=17179869184\n%s\n' "$(echo "$EXTRA" | tr ';' '\n')")
rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null 2>&1
for i in $(seq 1 120); do [ "$(sv "$(st)" duckdb_cdc_state)" = STOPPED ] && break; sleep 1; done
"${SSH[@]}" "ubuntu@$REP" "sudo systemctl stop mariadb; sudo tee $CONF/zzz-par.cnf >/dev/null; sudo install -m 0644 /srv/cdc/ckl_eng.so /usr/lib/mysql/plugin/ha_duckdb.so; sudo install -m 0644 /srv/cdc/ckl_cdc.so /usr/lib/mysql/plugin/duckdb_cdc.so; sudo sed -i 's/^plugin-load-add=DUCKDB_CDC=.*/plugin-load-add=DUCKDB_CDC=duckdb_cdc.so/' $CONF/z90-duckdb-cdc.cnf; sudo systemctl start mariadb; sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so | cut -c1-16 | tr '\n' ' '" <<< "$X" > "$R/install.txt" 2>&1
for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
rsql "SET GLOBAL duckdb_cdc_enabled=ON"
caught_up 900 /dev/null || { clog "[probe:$NAME] not caught up after install"; exit 1; }
if [ "$SKIPFRAG" != 1 ]; then
    clog "[probe:$NAME] fragmenting sbtest tables: $FRAG (CDC off, source idle)"
    rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null
    for i in $(seq 1 60); do [ "$(sv "$(st)" duckdb_cdc_state)" = STOPPED ] && break; sleep 1; done
    t0=$(date +%s)
    for n in $FRAG; do
        ( for r in $(seq 1 40); do
              "${SSH[@]}" -n "ubuntu@$REP" "sudo mariadb -N -e \"SELECT run_in_duckdb('BEGIN; CREATE TEMP TABLE fx AS SELECT * FROM cdc_bench.sbtest$n WHERE hash(id + $r) % 40 = 0; DELETE FROM cdc_bench.sbtest$n WHERE id IN (SELECT id FROM fx); INSERT INTO cdc_bench.sbtest$n SELECT * FROM fx; DROP TABLE fx; COMMIT')\"" >> "$R/frag$n.out" 2>&1
              [ $((r % 5)) = 0 ] && "${SSH[@]}" -n "ubuntu@$REP" "sudo mariadb -N -e \"SELECT run_in_duckdb('CHECKPOINT')\"" >> "$R/frag$n.out" 2>&1
          done ) &
    done
    wait
    rsql "SELECT run_in_duckdb('CHECKPOINT')" >> "$R/frag_ckpt.out" 2>&1
    clog "[probe:$NAME] fragmentation took $(( $(date +%s) - t0 )) s; db file $(ssh_rep 'sudo stat -c %s /var/lib/mysql/__duckdb.db')"
    rsql "SET GLOBAL duckdb_cdc_enabled=ON"
    caught_up 600 /dev/null || { clog "[probe:$NAME] not caught up after fragmentation"; exit 1; }
fi
st > "$R/cdc_before.txt"
"${SSH[@]}" -n "ubuntu@$REP" "sudo rm -rf /srv/cdc/ckl; sudo mkdir -p /srv/cdc/ckl; (sudo setsid bash -c 'echo \$\$ > /srv/cdc/ckl/sampler.pgid; exec bash /srv/cdc/ckl_node.sh /srv/cdc/ckl' > /dev/null 2>&1 < /dev/null &)"
sleep 3
T0=$(date +%s)
C0=$(sv "$(st)" duckdb_cdc_compactions)
if [ "${READER:-0}" = 1 ]; then
    "${SSH[@]}" -n "ubuntu@$REP" "(sudo setsid bash -c 'echo \$\$ > /srv/cdc/ckl/reader.pgid; mariadb -N -e \"BEGIN; SELECT COUNT(*) FROM cdc_bench.sbtest1; SELECT SLEEP($((DMAX + 5))); COMMIT;\" > /srv/cdc/ckl/reader.out 2>&1' > /dev/null 2>&1 < /dev/null &)"
    sleep 2
fi
P=4; PR=$(( RATE / P )); PT=$(( RATE / P / 50 )); [ $PT -lt 16 ] && PT=16
ssh_cli "cd /srv/cdc && rm -f ckl_*.out && set -a && . ./client_env.sh && set +a && (setsid bash -c 'echo \$\$ > /srv/cdc/ckl_sb.pgid; for i in \$(seq 1 $P); do sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=8 --table-size=10000000 --threads=$PT --rate=$PR --time=$DMAX --report-interval=10 --rand-seed=\$((\$(date +%s%N) % 1000000000 + 7919 * i)) --rand-type=uniform --point-selects=0 --range-selects=off --index-updates=1 --non-index-updates=1 --delete-inserts=1 --mysql-ignore-errors=1213,1020,1205 run > /srv/cdc/ckl_\$i.out 2>&1 & done; wait' > /dev/null 2>&1 < /dev/null &) ; sleep 1; echo started"
ok=0
while [ $(( $(date +%s) - T0 )) -lt "$DMAX" ]; do
    sleep 3
    s=$(st)
    c=$(sv "$s" duckdb_cdc_compactions); ph=$(sv "$s" duckdb_cdc_compaction_phase)
    if [ $(( c - C0 )) -ge "$NEED" ] && [ "$ph" = 0 ] && [ $(( $(date +%s) - T0 )) -ge "${MINW:-0}" ]; then ok=1; break; fi
done
T1=$(date +%s)
cleanup
sleep 2
stop_remote_pid /srv/cdc/ckl/sampler.pgid
echo "window_start=$T0 window_end=$T1 compactions_needed=$NEED reached=$ok" > "$R/timing.txt"
st > "$R/cdc_at_end.txt"
caught_up 900 /dev/null; drc=$?
"${SSH[@]}" -n "ubuntu@$REP" "sudo chown -R ubuntu /srv/cdc/ckl; sudo journalctl -u mariadb --since @$((T0 - 5)) --no-pager | grep -E 'checkpoint failed|ERROR|Warning|compaction' | grep -v 'Aborted connection' > /srv/cdc/ckl/journal.txt; sudo chown -R ubuntu /srv/cdc/ckl"
"${SCP[@]}" -r "ubuntu@$REP:/srv/cdc/ckl/." "$R/" >/dev/null 2>&1 < /dev/null
for n in 1 2 3 4 5 6 7 8; do rm -f "$R/sysbench_$n.out"; done
"${SCP[@]}" "ubuntu@$CLI:/srv/cdc/ckl_1.out" "$R/sysbench1.out" >/dev/null 2>&1 < /dev/null
python3 -I - "$R" > "$R/wal_summary.txt" <<'PY'
import re,sys
d=sys.argv[1]
rows=[]
for l in open(d+'/samples.txt'):
    f=dict(re.findall(r'(\w+)=(\S+)',l)); rows.append((float(l.split()[0]),f))
w=[int(f['wal'])/1048576 for t,f in rows]
print('samples',len(rows),'window_s',round(rows[-1][0]-rows[0][0]))
print('WAL MiB (1 s samples, window): mean %.1f max %.1f above200 %d'%(sum(w)/len(w),max(w),sum(1 for x in w if x>200)))
prev=None
for t,f in rows:
    ph=f['Duckdb_cdc_compaction_phase']
    if ph!=prev: print('t+%d phase %s wal %.0f MiB compactions %s failures %s'%(t-rows[0][0],ph,int(f['wal'])/1048576,f['Duckdb_cdc_compactions'],f['Duckdb_cdc_compaction_failures']))
    prev=ph
print('max applier no-progress s:', end=' ')
best=0;cur=0;last=None
for t,f in rows:
    a=f['Duckdb_cdc_applied']
    if a==last: cur+=1
    else: cur=0
    best=max(best,cur); last=a
print(best)
PY
clog "[probe:$NAME] done reached=$ok drained_rc=$drc :: $(head -2 "$R/wal_summary.txt" | tail -1)"
if [ "$GATE" = 1 ]; then
    for side in src rep; do
        ip=$SRC; par=4; [ $side = rep ] && { ip=$REP; par=2; }
        "${SSH[@]}" "ubuntu@$ip" "rm -f /srv/cdc/sum*.out; seq 1 8 | xargs -P $par -I{} bash -c 'for c in 0 1 2 3 4 5 6 7 8 9; do sudo mariadb --quick -N -e \"SELECT id,k,c,pad FROM cdc_bench.sbtest{} WHERE id>\$((c*1000000)) AND id<=\$(((c+1)*1000000)) ORDER BY id\" 2>>/srv/cdc/sum{}.err; done | sha256sum | cut -c1-16 > /srv/cdc/sum{}.out'; for n in 1 2 3 4 5 6 7 8; do echo \"sbtest\$n \$(cat /srv/cdc/sum\$n.out)\"; done" > "$R/sum_$side.txt" < /dev/null &
    done
    wait
    if diff -q "$R/sum_src.txt" "$R/sum_rep.txt" >/dev/null && [ "$(wc -l < "$R/sum_src.txt")" = 8 ] && ! grep -q ' $' "$R/sum_src.txt"; then v=MATCH; else v=DIFFER; fi
    for n in 1 2 3 4 5 6 7 8; do echo "sbtest$n rep $(rsql "SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_bench.sbtest$n" | tr '\t' ' ') src $(ssql "SELECT COUNT(*) FROM cdc_bench.sbtest$n")"; done > "$R/counts.txt" 2>&1
    awk '{if ($3 != $4 || $3 != $6) bad++} END{print (bad ? "COUNT_MISMATCH" : "COUNT_OK")}' "$R/counts.txt" > "$R/counts_verdict.txt"
    echo $v > "$R/verdict.txt"
    clog "[probe:$NAME] gate $v $(cat "$R/counts_verdict.txt")"
fi
