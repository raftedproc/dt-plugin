#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: proxy_ceiling.sh SHAPE WORKSPACE -- METRICS_COMMAND...

Steps the sysbench rate up through RATES and runs the ProxySQL scenarios in
SCENARIOS at every rate, one run each; the scenario order alternates from one
rate to the next. Every scenario run gets its own metrics window
<LABEL>-r<RATE>-<SCENARIO>, so CPU is reported per rate and scenario. Rate 0
is an unlimited run and never stops the ramp. Runs through ProxySQL (b, c)
also record the CPU of every ProxySQL thread and the ENA allowance counters of
the proxy node.

The ramp stops after the first rate at which a scenario delivers less than
STOP_PCT percent of the requested rate, or its p95 exceeds STOP_P95_X times
the p95 of that scenario at the first limited rate.

Environment:
  OUT          step artifact directory; the runs go next to it as OUT-r<RATE>-<SCENARIO>
  RATES        transactions per second, ascending, 0 = unlimited (default: 2000 3000 4000 5000 6000)
  SCENARIOS    run_proxysql.sh scenarios per rate (default: a b)
  THREADS      sysbench threads (default: 256)
  DURATION     measured seconds per run (default: 120)
  WARMUP       warmup seconds per run (default: 30)
  TABLES, TABLE_SIZE   fixture (default: 8, 10000000)
  STOP_PCT     delivered-rate threshold in percent (default: 95)
  STOP_P95_X   p95 growth threshold (default: 3)
  STAND_CMD    stand.sh to use (default: the one next to this script)

Writes OUT/summary.tsv: rate, scenario, delivered tx/s, queries/s, p95 ms,
client queue at the end, whether the numbers come from the final sysbench
report or from its per-second lines (a run stopped by a full event queue has
no final report), busiest ProxySQL worker thread in percent of one core and
the harness exit code. A failed run ends the ramp and keeps what was measured.
Exit code: 0, or the harness exit code when the very first run fails.
EOF
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
[ $# -ge 3 ] && [ "$3" = -- ] || { usage >&2; exit 2; }
SHAPE=$1
WS=$2
shift 3
METRICS=("$@")
OUT=${OUT:?OUT is required}
RATES=${RATES:-2000 3000 4000 5000 6000}
SCENARIOS=${SCENARIOS:-a b}
THREADS=${THREADS:-256}
DURATION=${DURATION:-120}
WARMUP=${WARMUP:-30}
TABLES=${TABLES:-8}
TABLE_SIZE=${TABLE_SIZE:-10000000}
STOP_PCT=${STOP_PCT:-95}
STOP_P95_X=${STOP_P95_X:-3}

for v in $RATES $THREADS $DURATION $WARMUP $TABLES $TABLE_SIZE $STOP_PCT $STOP_P95_X; do
  case $v in '' | *[!0-9]*) echo "not a number: $v" >&2; exit 2 ;; esac
done
for s in $SCENARIOS; do
  case $s in a | b | c) ;; *) echo "scenario must be a, b or c: $s" >&2; exit 2 ;; esac
done

mkdir -p "$OUT"
SUMMARY=$OUT/summary.tsv
printf 'rate\tscenario\ttps\tqps\tp95_ms\tqueue_end\tmeasure\tproxy_thread_max_pct\trc\n' > "$SUMMARY"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

PROXY_PROBE='
pid=
best=0
for p in $(pgrep -x proxysql); do
  n=$(ls /proc/$p/task 2>/dev/null | wc -l)
  if [ "$n" -gt "$best" ]; then best=$n; pid=$p; fi
done
echo "clk $(getconf CLK_TCK) now $(date +%s.%N)"
if [ -n "$pid" ]; then
  for t in /proc/$pid/task/*; do
    s=$(cat "$t/stat" 2>/dev/null) || continue
    comm=$(tr " " _ < "$t/comm")
    s=${s##*) }
    set -- $s
    echo "thread ${t##*/} $comm $(( ${12} + ${13} ))"
  done
fi
dev=$(ip route show default | awk "{print \$5; exit}")
sudo -n ethtool -S "$dev" 2>/dev/null | awk -F: "/allowance_exceeded/ {gsub(/ /, \"\", \$1); gsub(/ /, \"\", \$2); print \"ena \" \$1 \" \" \$2}"
'

proxy_probe() {
  "$STAND" "$SHAPE" "$WS" ssh proxy "$PROXY_PROBE" > "$1" 2>/dev/null || : > "$1"
}

busiest_thread_pct() {
  python3 -I - "$1" "$2" <<'PY'
import sys
names = {}
def read(path):
    clk, now, threads = None, None, {}
    for line in open(path):
        f = line.split()
        if f[:1] == ["clk"] and len(f) == 4:
            clk, now = float(f[1]), float(f[3])
        elif f[:1] == ["thread"] and len(f) == 4:
            threads[f[1]] = int(f[3])
            names[f[1]] = f[2]
    return clk, now, threads
c0, t0, a = read(sys.argv[1])
c1, t1, b = read(sys.argv[2])
if not c0 or not c1 or t1 <= t0 or not a or not b:
    print("-")
    sys.exit(0)
workers = [k for k in b if k in a and names.get(k, "").startswith("MySQLWorker")]
keys = workers or [k for k in b if k in a]
best = max(b[k] - a[k] for k in keys)
print("%.0f" % (100.0 * best / c1 / (t1 - t0)))
PY
}

measure_of() {
  local dir=$1 f
  f=$(find "$dir" -name sysbench-measure.txt -print -quit 2>/dev/null)
  [ -n "$f" ] || { printf -- '-\t-\t-\t-\t-'; return 0; }
  awk '
    /transactions:/ { gsub(/[()]/, "", $3); tps = $3 }
    /queries:/ && $2 ~ /^[0-9]+$/ { gsub(/[()]/, "", $3); qps = $3 }
    /95th percentile:/ { p95 = $3 }
    /^\[ *[0-9]+s \] thds:/ {
      for (i = 1; i < NF; i++) {
        if ($i == "tps:") { n++; st += $(i + 1) }
        if ($i == "qps:") sq += $(i + 1)
        if ($i == "(ms,95%):" && $(i + 1) + 0 > mp) mp = $(i + 1) + 0
      }
    }
    /queue length:/ { q = $6; sub(/,/, "", q) }
    END {
      src = "final"
      if (tps == "" && n > 0) { tps = sprintf("%.2f", st / n); qps = sprintf("%.2f", sq / n); p95 = mp; src = "interval" }
      if (tps == "") src = "-"
      printf "%s\t%s\t%s\t%s\t%s", (tps == "" ? "-" : tps), (qps == "" ? "-" : qps), (p95 == "" ? "-" : p95), (q == "" ? "-" : q), src
    }
  ' "$f"
}

declare -A BASE_P95=()
runs=0
i=0
for rate in $RATES; do
  order=$SCENARIOS
  if [ $((i % 2)) -eq 1 ]; then order=$(printf '%s\n' $SCENARIOS | tac | tr '\n' ' '); fi
  i=$((i + 1))
  short=0
  for s in $order; do
    sub=$OUT-r$rate-$s
    name=$(basename "$sub")
    "${METRICS[@]}" mark "$name" start || { log "metrics mark start failed for $sub"; exit 31; }
    log "rate $rate scenario $s: $sub"
    if [ "$s" != a ]; then proxy_probe "$OUT/$name.proxy-before.txt"; fi
    rc=0
    "$STAND" "$SHAPE" "$WS" harness run_proxysql.sh --scenario "$s" --runs 1 --duration "$DURATION" --warmup "$WARMUP" \
      --rate "$rate" --threads "$THREADS" --tables "$TABLES" --table-size "$TABLE_SIZE" --label "$name" || rc=$?
    pct=-
    if [ "$s" != a ]; then
      proxy_probe "$OUT/$name.proxy-after.txt"
      pct=$(busiest_thread_pct "$OUT/$name.proxy-before.txt" "$OUT/$name.proxy-after.txt")
    fi
    "${METRICS[@]}" mark "$name" end || { log "metrics mark end failed for $sub"; exit 31; }
    "${METRICS[@]}" report "$name" || log "metrics report failed for $sub"
    m=$(measure_of "$(dirname "$OUT")/$name")
    IFS=$'\t' read -r tps qps p95 queue src <<< "$m"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rate" "$s" "$tps" "$qps" "$p95" "$queue" "$src" "$pct" "$rc" >> "$SUMMARY"
    log "rate $rate scenario $s: tx/s $tps q/s $qps p95 $p95 ms queue $queue ($src) busiest proxy thread $pct% rc $rc"
    runs=$((runs + 1))
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
      if [ "$runs" -eq 1 ]; then log "the first run failed with rc $rc: the stand is not ready"; exit "$rc"; fi
      log "rate $rate scenario $s failed with rc $rc: the ramp stops here and keeps what it measured"
      short=1
      break
    fi
    [ "$rate" -gt 0 ] || continue
    if [ "$tps" = - ] || [ "$p95" = - ]; then short=1; continue; fi
    base=${BASE_P95[$s]:-}
    if [ -z "$base" ]; then BASE_P95[$s]=$p95; base=$p95; fi
    if python3 -I -c 'import sys; t, r, pct, p, b, x = map(float, sys.argv[1:]); sys.exit(0 if t < r * pct / 100 or p > b * x else 1)' \
      "$tps" "$rate" "$STOP_PCT" "$p95" "$base" "$STOP_P95_X"; then
      short=1
    fi
  done
  if [ "$short" -eq 1 ]; then
    log "rate $rate was not held by every scenario (delivered rate or p95): the ramp stops here"
    break
  fi
done
cat "$SUMMARY"
exit 0
