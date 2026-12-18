#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
SESSION=${SESSION:?SESSION name required}
SPEC=${SPEC:?SPEC file required: NAME|SO|EXTRA_CNF(; separated)|ENV|check}
N=${N:-3000000}
PREP_SO=${PREP_SO:?}
D=$A/drain/$SESSION
mkdir -p "$D"
cp "$SPEC" "$D/spec.txt"
CONF=/etc/mysql/mariadb.conf.d
exec 9>>"$LOCK2"
clog "[drain:$SESSION] waiting for cluster lock"
flock -x 9
clog "[drain:$SESSION] got cluster lock; N=$N"
st() { rsql "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" | tr '\t' '='; }
sv() { echo "$1" | awk -F= -v k="$2" 'tolower($1)==k{print $2}'; }
wait_stopped() { for i in $(seq 1 180); do [ "$(sv "$(st)" duckdb_cdc_state)" = STOPPED ] && return 0; sleep 1; done; return 1; }
ARMED=0
FINISHED=0
CHILD=
bgrun() { "$@" & CHILD=$!; wait $CHILD; local r=$?; CHILD=; return $r; }
stop_remote() { "${SSH[@]}" -n "ubuntu@$1" "p=\$(cat $2 2>/dev/null) && [ -n \"\$p\" ] && sudo kill -- -\$p 2>/dev/null; sudo rm -f $2"; }
finish() {
    [ "$ARMED" = 1 ] && [ "$FINISHED" = 0 ] || return 0
    FINISHED=1
    [ -n "$CHILD" ] && kill $CHILD 2>/dev/null
    stop_remote "$CLI" /srv/cdc/fill.pid
    stop_remote "$REP" /srv/cdc/node.pid
    ssh_rep "sudo systemctl stop mariadb; sudo rm -rf $CONF; sudo cp -a /srv/cdc/drain_orig/conf.d $CONF; sudo install -m 0644 /srv/cdc/drain_orig/ha_duckdb.so /usr/lib/mysql/plugin/ha_duckdb.so; sudo rm -f /usr/lib/mysql/plugin/duckdb_cdc.so; sudo rm -f /etc/systemd/system/mariadb.service.d/drain-env.conf; sudo systemctl daemon-reload; sudo systemctl start mariadb; sha256sum /usr/lib/mysql/plugin/ha_duckdb.so | cut -c1-16; ls $CONF | tr '\n' ' '" > "$D/finish.txt" 2>&1
    for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
    rsql "SET GLOBAL duckdb_cdc_enabled=ON" >/dev/null 2>&1
    clog "[drain:$SESSION] replica config and plugin restored ($(tr '\n' ' ' < "$D/finish.txt")); released cluster lock"
}
trap 'finish' EXIT
trap 'clog "[drain:$SESSION] signal received, restoring"; exit 1' INT TERM HUP
"${SCP[@]}" "$HERE/cdc_drain_node_fancy_kmb.sh" "ubuntu@$REP:/srv/cdc/drain_node_fancy.sh" || exit 1
"${SCP[@]}" "$PREP_SO" "ubuntu@$REP:/srv/cdc/drain_prep.so" || exit 1
rsql "SET GLOBAL duckdb_cdc_enabled=OFF" >/dev/null 2>&1; wait_stopped
ssh_rep "sudo systemctl stop mariadb; sudo rm -rf /srv/cdc/drain_orig; sudo mkdir -p /srv/cdc/drain_orig; sudo cp -a $CONF /srv/cdc/drain_orig/conf.d; sudo cp -a /usr/lib/mysql/plugin/ha_duckdb.so /srv/cdc/drain_orig/ha_duckdb.so
cd $CONF && for f in *; do case \$f in 50-*|60-*|duckdb.cnf|98-replica-base.cnf|99-enable-encryption.cnf.preset|z90-duckdb-cdc.cnf) ;; *) sudo rm -f \$f ;; esac; done
sudo sh -c \"grep -E '^\\[mariadbd\\]|^plugin-maturity|^plugin-load-add|^duckdb-dml-in-batch|^duckdb-cdc-(enabled|source-|server-id|database|stream|spool-|batch-)' /srv/cdc/drain_orig/conf.d/z90-duckdb-cdc.cnf > $CONF/z90-duckdb-cdc.cnf\"
sudo sed -i -e 's/^duckdb-cdc-enabled=.*/duckdb-cdc-enabled=OFF/' -e 's/^duckdb-cdc-batch-bytes=.*/duckdb-cdc-batch-bytes=33554432/' -e 's/^duckdb-cdc-spool-group-bytes=.*/duckdb-cdc-spool-group-bytes=33554432/' -e 's/^duckdb-cdc-spool-bytes=.*/duckdb-cdc-spool-bytes=8589934592/' $CONF/z90-duckdb-cdc.cnf
printf '[mariadbd]\nbind-address=0.0.0.0\ninnodb-buffer-pool-size=1G\nmax-connections=500\nskip-name-resolve\nduckdb-memory-limit=17179869184\n' | sudo tee $CONF/98-replica-base.cnf >/dev/null
printf '[mariadbd]\nduckdb-checkpoint-threshold=17179869184\n' | sudo tee $CONF/99-ckpt.cnf >/dev/null
sudo chmod 0640 $CONF/z90-duckdb-cdc.cnf; sudo chown root:mysql $CONF/z90-duckdb-cdc.cnf
sudo rm -f /etc/systemd/system/mariadb.service.d/drain-env.conf; sudo systemctl daemon-reload
sudo install -m 0644 /srv/cdc/drain_prep.so /usr/lib/mysql/plugin/ha_duckdb.so
sudo systemctl start mariadb; ls $CONF | tr '\n' ' '; ls -l /srv/cdc/drain_orig/conf.d/z90-duckdb-cdc.cnf $CONF/z90-duckdb-cdc.cnf" > "$D/prep_conf.txt" 2>&1; prc=$?
ARMED=1
[ $prc = 0 ] || { clog "[drain:$SESSION] prep conf failed"; finish; exit 1; }
for i in $(seq 1 120); do rsql "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
rsql "SET GLOBAL duckdb_cdc_enabled=ON" || { clog "[drain:$SESSION] cannot enable CDC"; finish; exit 1; }
caught=0
for i in $(seq 1 720); do
    read -r HF HP <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
    s=$(st)
    [ "$(sv "$s" duckdb_cdc_state)" = ERROR ] && { clog "[drain:$SESSION] CDC ERROR in prep: $(sv "$s" duckdb_cdc_error)"; break; }
    ap=$(sv "$s" duckdb_cdc_applied_position)
    if [ "$(sv "$s" duckdb_cdc_applied_file)" = "$HF" ] && [ -n "$ap" ] && [ $((HP - ap)) -le 200 ] && [ $((HP - ap)) -ge 0 ] && [ "$(sv "$s" duckdb_cdc_pending_records)" = 0 ]; then caught=1; break; fi
    sleep 5
done
[ $caught = 1 ] || { clog "[drain:$SESSION] replica did not catch up in prep"; finish; exit 1; }
rsql "SET GLOBAL duckdb_cdc_apply_hold=ON" || { clog "[drain:$SESSION] apply_hold failed"; finish; exit 1; }
sleep 3
s=$(st); A0=$(sv "$s" duckdb_cdc_applied)
clog "[drain:$SESSION] caught up at $HF:$HP, applied seq $A0; hold on; filling $N source transactions"
bgrun ssh_cli "cd /srv/cdc && . ./client_env.sh && setsid -w sh -c 'echo \$\$ > /srv/cdc/fill.pid; exec \"\$0\" \"\$@\"' sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=8 --table-size=10000000 --threads=256 --events=$N --time=0 --report-interval=10 --rand-seed=${SEED:-777} --rand-type=uniform --point-selects=0 --range-selects=off --index-updates=1 --non-index-updates=1 --delete-inserts=1 --mysql-ignore-errors=1213,1020,1205 run; r=\$?; rm -f /srv/cdc/fill.pid; exit \$r" > "$D/fill_sysbench.out" 2>&1
read -r HF HP <<< "$(ssql 'SHOW MASTER STATUS' | awk '{print $1, $2}')"
filled=0
for i in $(seq 1 360); do
    s=$(st)
    rp=$(sv "$s" duckdb_cdc_received_position)
    if [ "$(sv "$s" duckdb_cdc_received_file)" = "$HF" ] && [ -n "$rp" ] && [ $((HP - rp)) -le 200 ] && [ $((HP - rp)) -ge 0 ] && [ "$(sv "$s" duckdb_cdc_buffered_records)" = 0 ]; then filled=1; break; fi
    sleep 2
done
s=$(st); echo "$s" > "$D/status_after_fill.txt"
TARGET=$(sv "$s" duckdb_cdc_received); A1=$(sv "$s" duckdb_cdc_applied)
[ $filled = 1 ] && [ "$A1" = "$A0" ] || { clog "[drain:$SESSION] fill failed: filled=$filled applied $A0 -> $A1"; rsql "SET GLOBAL duckdb_cdc_apply_hold=OFF"; finish; exit 1; }
rsql "SET GLOBAL duckdb_cdc_enabled=OFF"; wait_stopped
ssh_rep "sudo systemctl stop mariadb; sudo rm -rf /srv/cdc/drain_snap; sudo mkdir -p /srv/cdc/drain_snap; sudo cp -a /var/lib/mysql /srv/cdc/drain_snap/mysql; sudo du -sh /srv/cdc/drain_snap/mysql /srv/cdc/drain_snap/mysql/duckdb_cdc /srv/cdc/drain_snap/mysql/__duckdb.db*; df -h / | tail -1" > "$D/snapshot.txt" 2>&1
echo "target=$TARGET a0=$A0 head=$HF:$HP n=$((TARGET - A0)) pending_bytes=$(sv "$s" duckdb_cdc_pending_bytes)" > "$D/META"
clog "[drain:$SESSION] snapshot taken: $(cat "$D/META") $(grep -E 'transactions:' "$D/fill_sysbench.out" | tr -s ' ') $(tr '\n' ' ' < "$D/snapshot.txt")"
while IFS='|' read -r NAME SO EXTRA ENVV CHK; do
    [ -z "$NAME" ] && continue
    case $NAME in \#*) continue ;; esac
    ENG=${SO%%+*}; CSO=
    [[ "$SO" == *+* ]] && CSO=${SO#*+}
    "${SCP[@]}" "$ENG" "ubuntu@$REP:/srv/cdc/drain_run.so" < /dev/null || { clog "[drain:$SESSION] $NAME scp failed"; continue; }
    if [ -n "$CSO" ]; then "${SCP[@]}" "$CSO" "ubuntu@$REP:/srv/cdc/drain_run_cdc.so" < /dev/null || { clog "[drain:$SESSION] $NAME cdc scp failed"; continue; }; fi
    X=$(printf '[mariadbd]\n%s\n' "$(echo "$EXTRA" | tr ';' '\n')")
    "${SSH[@]}" "ubuntu@$REP" "sudo systemctl stop mariadb; sudo tee $CONF/zz-drain-extra.cnf >/dev/null; sudo mkdir -p /etc/systemd/system/mariadb.service.d; if [ -n '$ENVV' ]; then printf '[Service]\nEnvironment=%s\n' '$ENVV' | sudo tee /etc/systemd/system/mariadb.service.d/drain-env.conf >/dev/null; else sudo rm -f /etc/systemd/system/mariadb.service.d/drain-env.conf; fi; sudo systemctl daemon-reload" <<< "$X"
    T0=$(date +%s)
    bgrun "${SSH[@]}" -n "ubuntu@$REP" "setsid -w bash -c 'echo \$\$ > /srv/cdc/node.pid; exec bash /srv/cdc/drain_node_fancy.sh $NAME /srv/cdc/drain_run.so $TARGET ${TIMEOUT:-2400} $CHK'; r=\$?; rm -f /srv/cdc/node.pid; exit \$r" > "$D/$NAME.node.out" 2>&1
    rc=$?
    "${SCP[@]}" -r "ubuntu@$REP:/srv/cdc/drain_out/$NAME" "$D/" < /dev/null >/dev/null 2>&1
    line=$(python3 "$HERE/cdc_drain_analyze.py" "$TARGET" "$D/$NAME" 2>&1 | tail -1)
    verdict=-
    if [[ "$CHK" == *check* ]] && [ $rc = 0 ]; then
        for side in src rep; do
            ip=$SRC; par=4; [ $side = rep ] && { ip=$REP; par=2; }
            "${SSH[@]}" "ubuntu@$ip" "rm -f /srv/cdc/sum*.out; seq 1 8 | xargs -P $par -I{} bash -c 'for c in 0 1 2 3 4 5 6 7 8 9; do sudo mariadb --quick -N -e \"SELECT id,k,c,pad FROM cdc_bench.sbtest{} WHERE id>\$((c*1000000)) AND id<=\$(((c+1)*1000000)) ORDER BY id\" 2>>/srv/cdc/sum{}.err; done | sha256sum | cut -c1-16 > /srv/cdc/sum{}.out'; for n in 1 2 3 4 5 6 7 8; do echo \"sbtest\$n \$(cat /srv/cdc/sum\$n.out)\"; done" > "$D/$NAME.sum_$side.txt" < /dev/null &
        done
        wait
        if diff -q "$D/$NAME.sum_src.txt" "$D/$NAME.sum_rep.txt" >/dev/null && [ "$(wc -l < "$D/$NAME.sum_src.txt")" = 8 ]; then verdict=MATCH; else verdict=DIFFER; fi
        echo $verdict > "$D/$NAME.verdict.txt"
        "${SSH[@]}" -n "ubuntu@$REP" "for n in 1 2 3 4 5 6 7 8; do sudo mariadb -N -e \"SELECT 'sbtest\$n', COUNT(*), COUNT(DISTINCT id) FROM cdc_bench.sbtest\$n\"; done" > "$D/$NAME.counts_rep.txt" 2>&1
        "${SSH[@]}" -n "ubuntu@$SRC" "for n in 1 2 3 4 5 6 7 8; do sudo mariadb -N -e \"SELECT 'sbtest\$n', COUNT(*) FROM cdc_bench.sbtest\$n\"; done" > "$D/$NAME.counts_src.txt" 2>&1
    fi
    clog "[drain:$SESSION] $NAME rc=$rc wall=$(( $(date +%s) - T0 ))s tables=$verdict :: $line"
done < "$D/spec.txt"
ssh_rep "sudo rm -f $CONF/zz-drain-extra.cnf"
finish
touch "$D/DONE"
