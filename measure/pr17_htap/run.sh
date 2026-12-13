#!/bin/bash
# run.sh LABEL RULES REPORTS SECS RATE THREADS   (RULES none|replica-reports)
set -u
LABEL=$1; RULES=$2; REPORTS=$3; SECS=${4:-300}; RATE=${5:-400}; THREADS=${6:-16}
B=$HOME/bench; . $B/env; OUT=$HOME/results/$LABEL; mkdir -p "$OUT"
ADMIN="mysql -h127.0.0.1 -P6032 -uadmin -padmin -N"
APP="mysql -h127.0.0.1 -P6033 -uapp -p$APP_PW sbtest -N"
REP_PAT='^SELECT (k % 100 AS bucket|k % 1000 AS b,|id, k FROM sbtest3 ORDER BY k)'
$ADMIN -e "DELETE FROM mysql_query_rules;"
case "$RULES" in
  replica-reports) $ADMIN -e "INSERT INTO mysql_query_rules (rule_id, active, match_pattern, destination_hostgroup, apply) VALUES (1, 1, '$REP_PAT', 30, 1);" ;;
esac
$ADMIN -e "LOAD MYSQL QUERY RULES TO RUNTIME; SELECT * FROM stats_mysql_query_digest_reset LIMIT 0;" >/dev/null
R1="SELECT k % 100 AS bucket, COUNT(*), AVG(LENGTH(c)) FROM sbtest1 GROUP BY bucket ORDER BY bucket"
R2="SELECT k % 1000 AS b, COUNT(*), SUM(id) FROM sbtest2 WHERE id BETWEEN 1 AND 8000000 GROUP BY b ORDER BY b"
R3="SELECT id, k FROM sbtest3 ORDER BY k LIMIT 20 OFFSET 5000000"
report_loop() {
  local end=$(( $(date +%s) + SECS ))
  while [ "$(date +%s)" -lt "$end" ]; do
    for q in R1 R2 R3; do
      local t0=$(date +%s.%N)
      if $APP -e "${!q}" >/dev/null 2>"$OUT/err-$1.txt"; then s=ok; else s=error; fi
      echo "$q $s $(echo "$(date +%s.%N) - $t0" | bc) $(date +%s)" >> "$OUT/reports-$1.txt"
      [ "$(date +%s)" -ge "$end" ] && break
    done
  done
}
echo "start $(date +%s)" > "$OUT/times.txt"
$B/lag.sh "$OUT" "$SECS" "$REP_ADDR" &
if [ "$REPORTS" = 1 ]; then report_loop a & report_loop b & fi
sysbench oltp_read_write --db-driver=mysql --mysql-host=127.0.0.1 --mysql-port=6033 \
  --mysql-user=app --mysql-password=$APP_PW --mysql-db=sbtest --tables=8 --table-size=10000000 \
  --threads=$THREADS --rate=$RATE --time="$SECS" --report-interval=10 --percentile=95 --histogram=off \
  run > "$OUT/sysbench.txt" 2>&1
wait
echo "end $(date +%s)" >> "$OUT/times.txt"
$ADMIN -e "SELECT hostgroup, SUM(count_star) FROM stats_mysql_query_digest GROUP BY hostgroup" > "$OUT/per-hostgroup.txt"
grep -E "transactions:|95th percentile|avg:|max:" "$OUT/sysbench.txt"
[ "$REPORTS" = 1 ] && cat "$OUT"/reports-*.txt | awk '{n[$1]++; s[$1]+=$3; e[$1]+=($2=="error")} END{for(q in n) printf "%s runs=%d avg=%.1fs errors=%d\n", q, n[q], s[q]/n[q], e[q]}'
cat "$OUT/per-hostgroup.txt"
