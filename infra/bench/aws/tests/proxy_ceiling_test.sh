#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

cat > "$tmp/stand" <<'X'
#!/usr/bin/env bash
shift 2
cmd=$1
shift
printf '%s %s\n' "$cmd" "$(printf '%s ' "$@" | tr '\n' ' ')" >> "$FAKE_LOG"
if [ "$cmd" = ssh ]; then
  [ "$1" = proxy ] || exit 1
  case $2 in *sampler*) ;; *) exit 1 ;; esac
  for n in 0 1 2 3; do
    printf 'sample\nclk 100 now %s.0\n' "$((1000 + n * 5))"
    if [ -n "${FAKE_THREAD_NAMES_3:-}" ]; then
      printf 'thread 11 PgSQLWorker0 %s\nthread 12 MySQLIdle0 %s\nthread 13 MySQLIdle1 %s\n' "$((n * 500))" "$((n * 400))" "$((n * 100))"
    else
      printf 'thread 11 Admin %s\nthread 12 MySQLWorker0 %s\nthread 13 MySQLWorker1 %s\n' "$((n * 500))" "$((n * 400))" "$((n * 100))"
    fi
    printf 'ena bw_out_allowance_exceeded %s\n' "$n"
  done
  if [ -n "${FAKE_CHILD_PIDS:-}" ]; then
    sleep 300 &
    echo $! >> "$FAKE_CHILD_PIDS"
    wait
  fi
  exit 0
fi
[ "$cmd" = harness ] || exit 0
rate= label= scen=
while [ $# -gt 0 ]; do
  case $1 in
    --rate) rate=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --scenario) scen=$2; shift 2 ;;
    *) shift ;;
  esac
done
cap=$FAKE_CAP_A
[ "$scen" = b ] && cap=$FAKE_CAP_B
tps=$rate
if [ "$rate" -eq 0 ] || [ "$rate" -gt "$cap" ]; then tps=$cap; fi
p95=10
[ "$scen" = b ] && [ "$rate" = "$FAKE_SLOW_RATE" ] && p95=31
mkdir -p "$FAKE_BENCH/$label/run-1"
{
  printf '    queries:                             %s (%s.00 per sec.)\n' "$((tps * 2400))" "$((tps * 20))"
  printf '    transactions:                        %s (%s.50 per sec.)\n' "$((tps * 120))" "$tps"
  printf '         95th percentile:                        %s.25\n' "$p95"
} > "$FAKE_BENCH/$label/run-1/sysbench-measure.txt"
if [ "$rate" = "$FAKE_RC_RATE" ] && [ "$scen" = "${FAKE_RC_SCEN:-b}" ]; then
  if [ "${FAKE_RC:-3}" = 1 ]; then
    printf '[ 1s ] thds: 256 tps: %s.00 qps: 100.00 (r/w/o: 1/1/1) lat (ms,95%%): 900.10 err/s: 0.00 reconn/s: 0.00\n[ 1s ] queue length: 77, concurrency: 256\n' "$((tps - 1))" > "$FAKE_BENCH/$label/run-1/sysbench-measure.txt"
  fi
  exit "${FAKE_RC:-3}"
fi
exit 0
X
cat > "$tmp/metrics" <<'X'
#!/usr/bin/env bash
printf 'metrics %s\n' "$*" >> "$FAKE_LOG"
X
chmod +x "$tmp/stand" "$tmp/metrics"

run_ramp() {
  local out=$1
  shift
  : > "$FAKE_LOG"
  rm -f "$FAKE_TICKS"
  env OUT="$tmp/bench/$out" STAND_CMD="$tmp/stand" "$@" "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/metrics" extra > "$tmp/out.txt" 2>&1
}
rows_of() { tail -n +2 "$tmp/bench/$1/summary.tsv" | cut -f1,2 | tr '\t\n' ': '; }

mkdir -p "$tmp/bench"
export FAKE_LOG=$tmp/calls.log FAKE_BENCH=$tmp/bench FAKE_TICKS=$tmp/ticks FAKE_CAP_A=9000 FAKE_CAP_B=3500 FAKE_RC_RATE=none FAKE_SLOW_RATE=none

run_ramp ceil-a1 RATES="2000 3000 4000 5000"
rc=$?
[ "$rc" -eq 0 ] && pass "a ramp that hits the ceiling exits 0" || fail "exit code $rc: $(tail -5 "$tmp/out.txt")"
rows=$(rows_of ceil-a1)
[ "$rows" = "2000:a 2000:b 3000:b 3000:a 4000:a 4000:b " ] && pass "the order alternates and the ramp stops after the first rate a scenario misses" || fail "rows: $rows"
line=$(awk -F'\t' '$1==4000 && $2=="b"' "$tmp/bench/ceil-a1/summary.tsv")
[ "$line" = $'4000\tb\t3500.50\t70000.00\t10.25\t-\tfinal\t80\t80\t3\t0' ] && pass "summary carries tx/s, queries/s, p95, the busiest proxy worker and the ENA counters" || fail "summary line: $line"
line=$(awk -F'\t' '$1==4000 && $2=="a"' "$tmp/bench/ceil-a1/summary.tsv")
[ "$(cut -f8 <<< "$line")" = - ] && pass "direct runs do not probe the proxy" || fail "direct line: $line"
[ -s "$tmp/bench/ceil-a1/ceil-a1-r2000-b.proxy-samples.txt" ] && grep -q '^ena ' "$tmp/bench/ceil-a1/ceil-a1-r2000-b.proxy-samples.txt" \
  && pass "proxy thread and ENA counters are kept next to the step" || fail "no proxy probe file"
order=$(sed -n '/mark ceil-a1-r2000-b start/,/report ceil-a1-r2000-b/p' "$FAKE_LOG" | awk '{print ($1 == "metrics" ? $3 "-" $5 : $1)}' | tr '\n' ' ')
[ "$order" = "mark-start ssh harness mark-end report- " ] || [ "$order" = "mark-start harness ssh mark-end report- " ] && pass "the metrics window wraps the probes and the harness run" || fail "order: $order"
grep -q -- '--threads 256 .*--label ceil-a1-r2000-a' "$FAKE_LOG" && pass "default 256 client threads" || fail "threads: $(grep harness "$FAKE_LOG" | head -1)"

FAKE_CAP_B=9000 FAKE_SLOW_RATE=3000 run_ramp ceil-a2 RATES="2000 3000 4000"
rows=$(rows_of ceil-a2)
[ "$rows" = "2000:a 2000:b 3000:b 3000:a " ] && pass "a p95 above three times the first rate stops the ramp" || fail "rows: $rows"

FAKE_CAP_B=9000 FAKE_RC_RATE=3000 run_ramp ceil-a3 RATES="2000 3000 4000" SCENARIOS=b
rc=$?
[ "$rc" -eq 0 ] && pass "a ceiling run (rc 3) leaves the step to the validator" || fail "exit code $rc"
[ "$(rows_of ceil-a3)" = "2000:b 3000:b 4000:b " ] && pass "a ceiling run that held its rate does not stop the ramp" || fail "$(rows_of ceil-a3)"
[ "$(awk -F'\t' '$1==3000 {print $11}' "$tmp/bench/ceil-a3/summary.tsv")" = 3 ] && pass "the harness exit code is kept in the summary" || fail "rc column: $(cat "$tmp/bench/ceil-a3/summary.tsv")"
grep -q 'scenario a' "$FAKE_LOG" && fail "scenario a ran although SCENARIOS=b" || pass "SCENARIOS limits the scenarios"

FAKE_CAP_B=9000 FAKE_RC_RATE=3000 FAKE_RC=1 run_ramp ceil-a7 RATES="2000 3000 4000"
rc=$?
[ "$rc" -eq 0 ] && [ "$(rows_of ceil-a7)" = "2000:a 2000:b 3000:b " ] && pass "a hard harness failure ends the ramp and keeps the step alive" || fail "rc $rc rows $(rows_of ceil-a7)"
line=$(awk -F'\t' '$1==3000' "$tmp/bench/ceil-a7/summary.tsv")
[ "$line" = $'3000\tb\t2999.00\t100.00\t900.1\t77\tinterval\t80\t80\t3\t1' ] && pass "a run without a final report is read from its per-second lines" || fail "line: $line"
FAKE_RC_RATE=2000 FAKE_RC_SCEN=a FAKE_RC=1 run_ramp ceil-a8 RATES="2000 3000"
[ "$?" -eq 1 ] && pass "a failure of the very first run fails the step" || fail "first-run failure not reported"

run_ramp ceil-a4 RATES="0 2000 3000"
rows=$(rows_of ceil-a4)
[ "$rows" = "0:a 0:b 2000:b 2000:a 3000:a 3000:b " ] && pass "an unlimited run does not stop the ramp" || fail "rows: $rows"
grep -q -- '--rate 0 ' "$FAKE_LOG" && pass "rate 0 reaches the harness" || fail "no unlimited run"

FAKE_CHILD_PIDS=$tmp/children run_ramp ceil-a9 RATES="2000" SCENARIOS=b
left=0
while read -r pid; do kill -0 "$pid" 2>/dev/null && { left=$((left + 1)); kill "$pid"; }; done < "$tmp/children"
[ "$left" -eq 0 ] && pass "stopping the sampler also stops the process the stand command started" || fail "$left sampler child process(es) left running"

FAKE_THREAD_NAMES_3=1 run_ramp ceil-a10 RATES="2000" SCENARIOS=b
[ "$(awk -F'\t' '$1==2000 {print $8}' "$tmp/bench/ceil-a10/summary.tsv")" = 80 ] && pass "ProxySQL 3 workers named MySQLIdle are measured, the PgSQL workers are not" || fail "ProxySQL 3 thread names: $(cat "$tmp/bench/ceil-a10/summary.tsv")"

run_ramp ceil-a5 RATES="2000 x"
[ "$?" -eq 2 ] && pass "a bad rate is a usage error" || fail "bad rate accepted"
"$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 > /dev/null 2>&1
[ "$?" -eq 2 ] && pass "a missing metrics command is a usage error" || fail "missing metrics command accepted"

cat > "$tmp/mfail" <<'X'
#!/usr/bin/env bash
[ "$1" = mark ] && exit 1
exit 0
X
chmod +x "$tmp/mfail"
: > "$FAKE_LOG"
OUT=$tmp/bench/ceil-a6 RATES="2000" STAND_CMD=$tmp/stand "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/mfail" > /dev/null 2>&1
rc=$?
[ "$rc" -eq 31 ] && ! grep -q harness "$FAKE_LOG" && pass "no load runs without a metrics window" || fail "metrics failure: rc $rc"

[ "$FAILED" -eq 0 ] || exit 1
