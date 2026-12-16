#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/lib/e4.sh"

CMD=${1:?usage: bctl_series.sh init|ledger|chain|parallel|queued|stress|integrity|teardown [options]}
shift
LAB=${BCTL_LAB:-/mnt/branch-ssd/e4/bc}
BIN=${BCTL_BIN:-/home/aleksei/Projects/our_venture/mdb-branching-localfix/target/release/branchctl}
PREFIX=/mnt/branch-ssd/mariadb-13.2.2
CLIENT=$PREFIX/bin/mariadb
OUT=
SIZE_MIB=12288
ROWS=570000
DEPTH=32
CHECKS="1 2 8 32"
KS="1 2 4 8 16"
RUNS=3
CYCLES=60
MODE=online
TAG=1

while [ $# -gt 0 ]; do
  case $1 in
    --out) OUT=$2; shift ;;
    --bin) BIN=$2; shift ;;
    --size-mib) SIZE_MIB=$2; shift ;;
    --rows) ROWS=$2; shift ;;
    --depth) DEPTH=$2; shift ;;
    --checks) CHECKS=$2; shift ;;
    --ks) KS=$2; shift ;;
    --runs) RUNS=$2; shift ;;
    --cycles) CYCLES=$2; shift ;;
    --mode) MODE=$2; shift ;;
    --tag) TAG=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$OUT" ] && mkdir -p "$OUT"

bc() { "$BIN" --root "$LAB" "$@"; }
q() {
  local name=$1
  shift
  runuser -u "$E4_USER" -- "$CLIENT" --no-defaults --protocol=SOCKET --socket="$LAB/run/$name/server.sock" --user="$E4_USER" -N -B "$@"
}
running() { bc status | python3 -c 'import json,sys; s=json.load(sys.stdin); print(" ".join(n for n,i in s["instances"].items() if i["running"]))'; }
stop_all_but_main() { for n in $(running); do [ "$n" = main ] || bc stop "$n" >/dev/null; done; }
SB=(sysbench /usr/share/sysbench/oltp_read_write.lua --db-driver=mysql --mysql-user="$E4_USER" --mysql-db=sbtest --tables=8)

case $CMD in
init)
  [ ! -e "$LAB" ] || { echo "$LAB exists" >&2; exit 1; }
  mkdir -p "$(dirname "$LAB")"
  bc init --size-mib "$SIZE_MIB" --server "$PREFIX/bin/mariadbd" --install-db "$PREFIX/scripts/mariadb-install-db" --client "$CLIENT" >/dev/null
  q main -e "CREATE DATABASE sbtest; CREATE DATABASE chain; CREATE TABLE chain.t (lvl INT PRIMARY KEY, at DATETIME(6)) ENGINE=InnoDB; INSERT INTO chain.t VALUES (0, NOW(6))"
  t0=$(e4_now_ms)
  runuser -u "$E4_USER" -- "${SB[@]}" --mysql-socket="$LAB/run/main/server.sock" --table-size="$ROWS" --threads=8 prepare > "$OUT/fill.txt"
  echo "fill_ms=$(( $(e4_now_ms) - t0 ))" > "$OUT/init.txt"
  ;&
ledger)
  q main <<'SQL'
DROP DATABASE IF EXISTS ledger;
CREATE DATABASE ledger;
USE ledger;
CREATE TABLE ledger.l (w INT, n BIGINT, a INT, b INT, x INT, PRIMARY KEY (w, n)) ENGINE=InnoDB;
CREATE TABLE ledger.acct (id INT PRIMARY KEY, bal BIGINT) ENGINE=InnoDB;
INSERT INTO ledger.acct SELECT seq, 1000 FROM seq_1_to_100;
DELIMITER //
CREATE PROCEDURE ledger.run(IN pw INT, IN ms INT)
BEGIN
  DECLARE n BIGINT DEFAULT 0;
  DECLARE a INT;
  DECLARE b INT;
  DECLARE x INT;
  DECLARE t_end DATETIME(6);
  SELECT COALESCE(MAX(l.n), 0) INTO n FROM ledger.l l WHERE l.w = pw;
  SET t_end = SYSDATE(6) + INTERVAL ms * 1000 MICROSECOND;
  WHILE SYSDATE(6) < t_end DO
    SET n = n + 1;
    SET a = FLOOR(1 + RAND() * 100);
    SET b = FLOOR(1 + RAND() * 100);
    SET x = FLOOR(1 + RAND() * 50);
    START TRANSACTION;
    INSERT INTO ledger.l VALUES (pw, n, a, b, x);
    IF a < b THEN
      UPDATE ledger.acct SET bal = bal - x WHERE id = a;
      UPDATE ledger.acct SET bal = bal + x WHERE id = b;
    ELSE
      UPDATE ledger.acct SET bal = bal + x WHERE id = b;
      UPDATE ledger.acct SET bal = bal - x WHERE id = a;
    END IF;
    COMMIT;
  END WHILE;
END//
DELIMITER ;
SQL
  q main -e "SELECT VERSION(), @@innodb_buffer_pool_size, @@innodb_flush_log_at_trx_commit, @@log_bin" >> "$OUT/init.txt"
  du -sb "$LAB/fs/instances/main" >> "$OUT/init.txt"
  ;;

chain)
  CSV=$OUT/chain-$TAG.csv
  echo "depth,cmd_ms,inner_ms,ready_check_ms,write_ms,scan_ms,used_bytes,rss_kib,markers_ok,sums_ok,check_ok,rc" > "$CSV"
  declare -a BASE_SUM
  for t in 1 2 3 4 5 6 7 8; do BASE_SUM[$t]=$(q main -e "SELECT SUM(k) FROM sbtest.sbtest$t"); done
  prev=main
  for d in $(seq 1 "$DEPTH"); do
    name=t${TAG}d$d
    t0=$(e4_now_ms)
    rc=0
    bc branch create "$name" --from "$prev" > "$OUT/chain-$TAG-$d.out" 2> "$OUT/chain-$TAG-$d.err" || rc=$?
    cmd_ms=$(( $(e4_now_ms) - t0 ))
    inner=$(grep -o 'restart: [0-9]*' "$OUT/chain-$TAG-$d.err" | awk '{print $2}' | head -1)
    if [ "$rc" -ne 0 ]; then
      echo "$d,$cmd_ms,$inner,,,,,,,,,$rc" >> "$CSV"
      e4_log "chain depth $d failed rc=$rc: $(cat "$OUT/chain-$TAG-$d.err")"
      break
    fi
    [ "$prev" = main ] || bc stop "$prev" >/dev/null
    t0=$(e4_now_ms)
    q "$name" -e "SELECT 1" >/dev/null
    ready_ms=$(( $(e4_now_ms) - t0 ))
    tt=$(( (d - 1) % 8 + 1 ))
    t0=$(e4_now_ms)
    q "$name" -e "INSERT INTO chain.t VALUES ($d, NOW(6)); UPDATE sbtest.sbtest$tt SET k = k + 1 WHERE id <= 10000"
    write_ms=$(( $(e4_now_ms) - t0 ))
    t0=$(e4_now_ms)
    q "$name" -e "SELECT COUNT(*), SUM(LENGTH(c)) FROM sbtest.sbtest1" >/dev/null
    scan_ms=$(( $(e4_now_ms) - t0 ))
    markers=$(q "$name" -e "SELECT COUNT(*) = $((d + 1)) AND MIN(lvl) = 0 AND MAX(lvl) = $d FROM chain.t")
    sums_ok=
    check_ok=
    if [[ " $CHECKS " == *" $d "* ]]; then
      sums_ok=1
      for t in 1 2 3 4 5 6 7 8; do
        hits=$(( (d - t) >= 0 ? (d - t) / 8 + 1 : 0 ))
        want=$(( BASE_SUM[t] + hits * 10000 ))
        got=$(q "$name" -e "SELECT SUM(k) FROM sbtest.sbtest$t")
        [ "$got" = "$want" ] || { sums_ok=0; e4_log "depth $d sbtest$t sum $got want $want"; }
      done
      bad=$(q "$name" -e "CHECK TABLE chain.t, sbtest.sbtest1, sbtest.sbtest2, sbtest.sbtest3, sbtest.sbtest4, sbtest.sbtest5, sbtest.sbtest6, sbtest.sbtest7, sbtest.sbtest8" | awk -F'\t' '$3 == "status" && $4 != "OK"' | wc -l)
      check_ok=$([ "$bad" -eq 0 ] && echo 1 || echo 0)
    fi
    pid=$(bc status | python3 -c "import json,sys; print(json.load(sys.stdin)['instances']['$name']['pid'])")
    echo "$d,$cmd_ms,$inner,$ready_ms,$write_ms,$scan_ms,$(e4_used_bytes "$LAB/fs"),$(e4_rss_kib "$pid"),$markers,$sums_ok,$check_ok,$rc" >> "$CSV"
    e4_log "chain $TAG depth $d: cmd $cmd_ms ms (inner $inner), scan $scan_ms ms, markers $markers sums $sums_ok check $check_ok"
    prev=$name
  done
  [ "$prev" = main ] || bc stop "$prev" >/dev/null
  iso=$(q main -e "SELECT COUNT(*) FROM chain.t")
  echo "main_chain_rows=$iso" >> "$OUT/chain-$TAG.meta"
  ;;

parallel)
  CSV=$OUT/parallel.csv
  echo "run,k,job,rc,ms,error" > "$CSV"
  for r in $(seq 1 "$RUNS"); do
    for k in $KS; do
      pids=()
      for i in $(seq 1 "$k"); do
        ( t0=$(e4_now_ms); rc=0; bc branch create "p${r}k${k}j$i" --from main >/dev/null 2> "$OUT/p-$r-$k-$i.err" || rc=$?; echo "$rc $(( $(e4_now_ms) - t0 ))" > "$OUT/p-$r-$k-$i.res" ) &
        pids+=($!)
      done
      for p in "${pids[@]}"; do wait "$p" || true; done
      for i in $(seq 1 "$k"); do
        read -r rc ms < "$OUT/p-$r-$k-$i.res"
        err=$(tr '\n,' '  ' < "$OUT/p-$r-$k-$i.err" | cut -c1-120)
        echo "$r,$k,$i,$rc,$ms,$err" >> "$CSV"
      done
      e4_log "parallel run $r k=$k: ok $(awk -F, -v r="$r" -v k="$k" '$1 == r && $2 == k && $4 == 0' "$CSV" | wc -l)/$k"
      stop_all_but_main
    done
  done
  ;;

queued)
  CSV=$OUT/queued-$MODE.csv
  echo "run,k,job,rc,start_ms,end_ms,cmd_ms,rss_kib" > "$CSV"
  flag=
  [ "$MODE" = online ] && flag=--online
  for r in $(seq 1 "$RUNS"); do
    for k in $KS; do
      T0=$(e4_now_ms)
      pids=()
      for i in $(seq 1 "$k"); do
        ( flock -o "$LAB.queue" bash -c "t0=\$(date +%s%N); rc=0; '$BIN' --root '$LAB' branch create 'q${MODE:0:2}${TAG}${r}k${k}j$i' --from main $flag >/dev/null 2> '$OUT/q-$MODE-$r-$k-$i.err' || rc=\$?; echo \"\$rc \$(( t0 / 1000000 )) \$(( \$(date +%s%N) / 1000000 ))\" > '$OUT/q-$MODE-$r-$k-$i.res'" ) &
        pids+=($!)
      done
      for p in "${pids[@]}"; do wait "$p" || true; done
      total_rss=0
      for i in $(seq 1 "$k"); do
        read -r rc s e < "$OUT/q-$MODE-$r-$k-$i.res"
        name=q${MODE:0:2}${TAG}${r}k${k}j$i
        pid=$(bc status | python3 -c "import json,sys; print(json.load(sys.stdin)['instances'].get('$name',{}).get('pid') or 0)")
        rss=$(e4_rss_kib "$pid")
        total_rss=$((total_rss + rss))
        echo "$r,$k,$i,$rc,$((s - T0)),$((e - T0)),$((e - s)),$rss" >> "$CSV"
      done
      span=$(awk -F, -v r="$r" -v k="$k" '$1 == r && $2 == k && $6 > m {m = $6} END {print m}' "$CSV")
      e4_log "queued $MODE run $r k=$k: makespan $span ms, rss $((total_rss / 1024)) MiB"
      stop_all_but_main
    done
  done
  ;;

stress)
  CSV=$OUT/stress-$TAG.csv
  echo "cycle,rc,ms,error" > "$CSV"
  STOPF=$OUT/stress-$TAG.stop
  rm -f "$STOPF"
  lp=()
  for w in 11 12 13 14 15 16 17 18; do
    ( while [ ! -e "$STOPF" ]; do q main -e "CALL ledger.run($w, 3000)" >/dev/null 2>&1 || sleep 0.2; done ) &
    lp+=($!)
  done
  sleep 3
  for c in $(seq 1 "$CYCLES"); do
    t0=$(e4_now_ms)
    rc=0
    bc snapshot "st${TAG}c$c" --from main >/dev/null 2> "$OUT/stress-$TAG-$c.err" || rc=$?
    ms=$(( $(e4_now_ms) - t0 ))
    err=$({ grep -v '^offline shutdown' "$OUT/stress-$TAG-$c.err" || true; } | tr '\n,' '  ' | cut -c1-160)
    echo "$c,$rc,$ms,$err" >> "$CSV"
    if [ "$rc" -ne 0 ]; then
      e4_log "stress $TAG cycle $c rc=$rc: $err"
      if [ "$(running | grep -cw main)" -eq 0 ]; then bc start main >/dev/null 2>> "$OUT/stress-$TAG-recover.err" || { e4_log "main recovery failed"; break; }; fi
    fi
  done
  touch "$STOPF"
  for p in "${lp[@]}"; do wait "$p" || true; done
  echo "commits=$(q main -e 'SELECT COUNT(*) FROM ledger.l WHERE w > 10')" >> "$OUT/stress-$TAG.meta"
  e4_log "stress $TAG: failures $(awk -F, 'NR > 1 && $2 != 0' "$CSV" | wc -l)/$CYCLES"
  ;;

integrity)
  CSV=$OUT/integrity-$MODE.csv
  echo "run,mode,cmd_ms,before_max,branch_max,after_max,prefix_ok,in_window,acct_sum_ok,acct_replay_ok,ledger_hash_ok,sbtest_checksum_ok,check_ok,rc" > "$CSV"
  declare -A SRC_CK
  for t in 1 2 3 4 5 6 7 8; do SRC_CK[$t]=$(q main -e "CHECKSUM TABLE sbtest.sbtest$t" | cut -f2); done
  flag=
  [ "$MODE" = online ] && flag=--online
  for r in $(seq 1 "$RUNS"); do
    name=i${MODE:0:2}$r
    wp=()
    for w in 1 2 3 4; do
      ( q main -e "CALL ledger.run($w, 25000)" >/dev/null 2>&1 || true ) &
      wp+=($!)
    done
    sleep 8
    before=$(q main -e "SELECT GROUP_CONCAT(w, ':', m ORDER BY w) FROM (SELECT w, MAX(n) m FROM ledger.l GROUP BY w) z")
    t0=$(e4_now_ms)
    rc=0
    bc branch create "$name" --from main $flag > "$OUT/i-$MODE-$r.out" 2> "$OUT/i-$MODE-$r.err" || rc=$?
    cmd_ms=$(( $(e4_now_ms) - t0 ))
    if [ "$MODE" = online ]; then
      after=$(q main -e "SELECT GROUP_CONCAT(w, ':', m ORDER BY w) FROM (SELECT w, MAX(n) m FROM ledger.l GROUP BY w) z")
    fi
    for p in "${wp[@]}"; do wait "$p" || true; done
    [ "$MODE" = online ] || after=$(q main -e "SELECT GROUP_CONCAT(w, ':', m ORDER BY w) FROM (SELECT w, MAX(n) m FROM ledger.l GROUP BY w) z")
    if [ "$rc" -ne 0 ]; then
      echo "$r,$MODE,$cmd_ms,$before,,$after,,,,,,,,$rc" >> "$CSV"
      e4_log "integrity $MODE run $r failed: $(cat "$OUT/i-$MODE-$r.err")"
      continue
    fi
    bm=$(q "$name" -e "SELECT GROUP_CONCAT(w, ':', m ORDER BY w) FROM (SELECT w, MAX(n) m FROM ledger.l GROUP BY w) z")
    prefix_ok=$(q "$name" -e "SELECT COUNT(*) = 0 FROM (SELECT w, COUNT(*) c, MAX(n) m, MIN(n) lo FROM ledger.l GROUP BY w) z WHERE c <> m OR lo <> 1")
    in_window=$(python3 -c '
import sys
p = lambda s: dict((int(k), int(v)) for k, v in (x.split(":") for x in s.split(",")))
b, m, a = p(sys.argv[1]), p(sys.argv[2]), p(sys.argv[3])
print(int(all(b[w] <= m.get(w, 0) <= a[w] for w in b)))' "$before" "$bm" "$after")
    acct_sum_ok=$(q "$name" -e "SELECT SUM(bal) = 100000 FROM ledger.acct")
    acct_replay_ok=$(q "$name" -e "SELECT COUNT(*) = 0 FROM ledger.acct ac LEFT JOIN (SELECT id, SUM(d) s FROM (SELECT a id, -x d FROM ledger.l UNION ALL SELECT b, x FROM ledger.l) q GROUP BY id) e ON e.id = ac.id WHERE ac.bal <> 1000 + COALESCE(e.s, 0)")
    cond=$(python3 -c 'import sys; print(" OR ".join(f"(w = {k} AND n <= {v})" for k, v in (x.split(":") for x in sys.argv[1].split(","))))' "$bm")
    hb=$(q "$name" -e "SELECT COUNT(*), SUM(CRC32(CONCAT_WS(',', w, n, a, b, x))) FROM ledger.l")
    hs=$(q main -e "SELECT COUNT(*), SUM(CRC32(CONCAT_WS(',', w, n, a, b, x))) FROM ledger.l WHERE $cond")
    ledger_hash_ok=$([ "$hb" = "$hs" ] && echo 1 || echo 0)
    ck_ok=1
    for t in 1 2 3 4 5 6 7 8; do
      got=$(q "$name" -e "CHECKSUM TABLE sbtest.sbtest$t" | cut -f2)
      [ "$got" = "${SRC_CK[$t]}" ] || { ck_ok=0; e4_log "sbtest$t checksum $got vs ${SRC_CK[$t]}"; }
    done
    bad=$(q "$name" -e "CHECK TABLE ledger.l, ledger.acct, sbtest.sbtest1, sbtest.sbtest2, sbtest.sbtest3, sbtest.sbtest4, sbtest.sbtest5, sbtest.sbtest6, sbtest.sbtest7, sbtest.sbtest8" | awk -F'\t' '$3 == "status" && $4 != "OK"' | wc -l)
    check_ok=$([ "$bad" -eq 0 ] && echo 1 || echo 0)
    grep -E 'Rolled back|Recovering|crash' "$LAB/run/$name/server.err" > "$OUT/i-$MODE-$r.recovery" || true
    echo "$r,$MODE,$cmd_ms,${before//,/ },${bm//,/ },${after//,/ },$prefix_ok,$in_window,$acct_sum_ok,$acct_replay_ok,$ledger_hash_ok,$ck_ok,$check_ok,$rc" >> "$CSV"
    e4_log "integrity $MODE run $r: before $before branch $bm after $after prefix $prefix_ok window $in_window sum $acct_sum_ok replay $acct_replay_ok hash $ledger_hash_ok checksum $ck_ok check $check_ok"
    bc stop "$name" >/dev/null
  done
  ;;

teardown)
  for n in $(running); do bc stop "$n" >/dev/null || true; done
  bc unmount >/dev/null
  rm -rf "$LAB" "$LAB.queue"
  ;;

*) echo "unknown command $CMD" >&2; exit 2 ;;
esac
