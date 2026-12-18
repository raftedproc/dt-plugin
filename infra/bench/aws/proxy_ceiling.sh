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
also sample the CPU of every ProxySQL thread and the ENA allowance counters of
the proxy node every SAMPLE_S seconds while the run lasts.

The ramp stops after the first rate at which a scenario delivers less than
STOP_PCT percent of the requested rate, or its p95 exceeds both STOP_P95_X
times and STOP_P95_MIN_MS milliseconds over the p95 of that scenario at the
first limited rate.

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
  STOP_P95_MIN_MS   smallest p95 growth that stops the ramp (default: 20)
  SAMPLE_S     ProxySQL thread sampling interval in seconds (default: 5)
  STAND_CMD    stand.sh to use (default: the one next to this script)

Writes OUT/summary.tsv: rate, scenario, delivered tx/s, queries/s, p95 ms,
client queue at the end, whether the numbers come from the final sysbench
report or from its per-second lines (a run stopped by a full event queue has
no final report), the median and 90th percentile over the sampling intervals
of the busiest ProxySQL worker thread in percent of one core, the growth of
the ENA allowance counters and the harness exit code. A failed run ends the ramp and keeps what was measured.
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
STOP_P95_MIN_MS=${STOP_P95_MIN_MS:-20}
SAMPLE_S=${SAMPLE_S:-5}

for v in $RATES $THREADS $DURATION $WARMUP $TABLES $TABLE_SIZE $STOP_PCT $STOP_P95_X $STOP_P95_MIN_MS $SAMPLE_S; do
  case $v in '' | *[!0-9]*) echo "not a number: $v" >&2; exit 2 ;; esac
done
for s in $SCENARIOS; do
  case $s in a | b | c) ;; *) echo "scenario must be a, b or c: $s" >&2; exit 2 ;; esac
done

mkdir -p "$OUT"
SUMMARY=$OUT/summary.tsv
printf 'rate\tscenario\ttps\tqps\tp95_ms\tqueue_end\tmeasure\tproxy_worker_p50_pct\tproxy_worker_p90_pct\tena_allowance_exceeded\trc\n' > "$SUMMARY"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

PROXY_SAMPLER='
count=$1
every=$2
n=0
while [ "$n" -lt "$count" ]; do
  echo "sample"
  pid=
  best=0
  for p in $(pgrep -x proxysql); do
    k=$(ls /proc/$p/task 2>/dev/null | wc -l)
    if [ "$k" -gt "$best" ]; then best=$k; pid=$p; fi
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
  n=$((n + 1))
  sleep "$every"
done
'

sampler_start() {
  local count=$(( (WARMUP + DURATION + 900) / SAMPLE_S ))
  "$STAND" "$SHAPE" "$WS" ssh proxy "bash -c $(printf '%q' "$PROXY_SAMPLER") sampler $count $SAMPLE_S" > "$1" 2>/dev/null &
  SAMPLER_PID=$!
}

sampler_stop() {
  pkill -TERM -P "$SAMPLER_PID" 2>/dev/null || true
  kill "$SAMPLER_PID" 2>/dev/null || true
  wait "$SAMPLER_PID" 2>/dev/null || true
}

proxy_load() {
  python3 -I - "$1" <<'PY'
import sys
samples, cur = [], None
for line in open(sys.argv[1]):
    f = line.split()
    if f == ["sample"]:
        cur = {"clk": None, "now": None, "threads": {}, "names": {}, "ena": {}}
        samples.append(cur)
    elif cur is None:
        continue
    elif f[:1] == ["clk"] and len(f) == 4:
        cur["clk"], cur["now"] = float(f[1]), float(f[3])
    elif f[:1] == ["thread"] and len(f) == 4:
        cur["threads"][f[1]] = int(f[3])
        cur["names"][f[1]] = f[2]
    elif f[:1] == ["ena"] and len(f) == 3:
        cur["ena"][f[1]] = int(f[2])
samples = [s for s in samples if s["clk"] and s["threads"]]
pcts = []
for a, b in zip(samples, samples[1:]):
    dt = b["now"] - a["now"]
    keys = [k for k in b["threads"] if k in a["threads"]]
    workers = [k for k in keys if b["names"][k].startswith("MySQLWorker")] or [k for k in keys if b["names"][k] == "proxysql"] or keys
    if dt <= 0 or not workers:
        continue
    pcts.append(100.0 * max(b["threads"][k] - a["threads"][k] for k in workers) / b["clk"] / dt)
def q(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(p * (len(v) - 1))))]
ena = "-"
if len(samples) >= 2 and samples[0]["ena"]:
    ena = str(sum(samples[-1]["ena"].get(k, v) - v for k, v in samples[0]["ena"].items()))
if pcts:
    print("%.0f\t%.0f\t%s" % (q(pcts, 0.5), q(pcts, 0.9), ena))
else:
    print("-\t-\t%s" % ena)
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
  if [ $((i % 2)) -eq 1 ]; then
    order=
    for s in $SCENARIOS; do order="$s $order"; done
  fi
  i=$((i + 1))
  short=0
  for s in $order; do
    sub=$OUT-r$rate-$s
    name=$(basename "$sub")
    if ! "${METRICS[@]}" mark "$name" start; then
      if [ "$runs" -eq 0 ]; then log "metrics mark start failed for $sub: no load without a metrics window"; exit 31; fi
      log "metrics mark start failed for $sub: the ramp stops here and keeps what it measured"
      short=1
      break
    fi
    log "rate $rate scenario $s: $sub"
    if [ "$s" != a ]; then sampler_start "$OUT/$name.proxy-samples.txt"; fi
    rc=0
    "$STAND" "$SHAPE" "$WS" harness run_proxysql.sh --scenario "$s" --runs 1 --duration "$DURATION" --warmup "$WARMUP" \
      --rate "$rate" --threads "$THREADS" --tables "$TABLES" --table-size "$TABLE_SIZE" --label "$name" || rc=$?
    load=$'-\t-\t-'
    if [ "$s" != a ]; then
      sampler_stop
      load=$(proxy_load "$OUT/$name.proxy-samples.txt")
    fi
    "${METRICS[@]}" mark "$name" end || log "metrics mark end failed for $sub"
    "${METRICS[@]}" report "$name" || log "metrics report failed for $sub"
    m=$(measure_of "$(dirname "$OUT")/$name")
    IFS=$'\t' read -r tps qps p95 queue src <<< "$m"
    IFS=$'\t' read -r w50 w90 ena <<< "$load"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rate" "$s" "$tps" "$qps" "$p95" "$queue" "$src" "$w50" "$w90" "$ena" "$rc" >> "$SUMMARY"
    log "rate $rate scenario $s: tx/s $tps q/s $qps p95 $p95 ms queue $queue ($src) busiest proxy worker p50 $w50% p90 $w90% ENA $ena rc $rc"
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
    if python3 -I -c 'import sys; t, r, pct, p, b, x, m = map(float, sys.argv[1:]); sys.exit(0 if t < r * pct / 100 or p > max(b * x, b + m) else 1)' \
      "$tps" "$rate" "$STOP_PCT" "$p95" "$base" "$STOP_P95_X" "$STOP_P95_MIN_MS"; then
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
