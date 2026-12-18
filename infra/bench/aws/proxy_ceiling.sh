#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: proxy_ceiling.sh SHAPE WORKSPACE -- METRICS_COMMAND...

Steps the sysbench rate up through RATES and runs the ProxySQL scenarios in
SCENARIOS at every rate, one run each. Every scenario run gets its own metrics
window <LABEL>-r<RATE>-<SCENARIO>, so CPU is reported per rate and scenario.
The ramp stops after the first rate at which a scenario delivers less than
STOP_PCT percent of the requested rate.

Environment:
  OUT         step artifact directory; the runs go next to it as OUT-r<RATE>-<SCENARIO>
  RATES       transactions per second, ascending (default: 2000 3000 4000 5000 6000)
  SCENARIOS   run_proxysql.sh scenarios per rate (default: a b)
  THREADS     sysbench threads (default: 256)
  DURATION    measured seconds per run (default: 120)
  WARMUP      warmup seconds per run (default: 30)
  TABLES, TABLE_SIZE   fixture (default: 8, 10000000)
  STOP_PCT    stop threshold in percent of the requested rate (default: 90)
  STAND_CMD   stand.sh to use (default: the one next to this script)

Writes OUT/summary.tsv: rate, scenario, delivered tx/s, p95 ms, harness exit code.
Exit code: the first non-zero harness exit code, or 0.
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
STOP_PCT=${STOP_PCT:-90}

for v in $RATES $THREADS $DURATION $WARMUP $TABLES $TABLE_SIZE $STOP_PCT; do
  case $v in '' | *[!0-9]*) echo "not a number: $v" >&2; exit 2 ;; esac
done
for s in $SCENARIOS; do
  case $s in a | b | c) ;; *) echo "scenario must be a, b or c: $s" >&2; exit 2 ;; esac
done

mkdir -p "$OUT"
SUMMARY=$OUT/summary.tsv
printf 'rate\tscenario\ttps\tp95_ms\trc\n' > "$SUMMARY"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

measure_of() {
  local dir=$1 f
  f=$(find "$dir" -name sysbench-measure.txt -print -quit 2>/dev/null)
  [ -n "$f" ] || { printf -- '-\t-'; return 0; }
  awk '
    /transactions:/ { gsub(/[()]/, "", $3); tps = $3 }
    /95th percentile:/ { p95 = $3 }
    END { printf "%s\t%s", (tps == "" ? "-" : tps), (p95 == "" ? "-" : p95) }
  ' "$f"
}

first_rc=0
for rate in $RATES; do
  short=0
  for s in $SCENARIOS; do
    sub=$OUT-r$rate-$s
    "${METRICS[@]}" mark "$(basename "$sub")" start || { log "metrics mark start failed for $sub"; exit 31; }
    log "rate $rate scenario $s: $sub"
    rc=0
    "$STAND" "$SHAPE" "$WS" harness run_proxysql.sh --scenario "$s" --runs 1 --duration "$DURATION" --warmup "$WARMUP" \
      --rate "$rate" --threads "$THREADS" --tables "$TABLES" --table-size "$TABLE_SIZE" --label "$(basename "$sub")" || rc=$?
    "${METRICS[@]}" mark "$(basename "$sub")" end || { log "metrics mark end failed for $sub"; exit 31; }
    "${METRICS[@]}" report "$(basename "$sub")" || log "metrics report failed for $sub"
    m=$(measure_of "$(dirname "$OUT")/$(basename "$sub")")
    printf '%s\t%s\t%s\t%s\n' "$rate" "$s" "$m" "$rc" >> "$SUMMARY"
    log "rate $rate scenario $s: tps/p95 ${m//$'\t'/ } rc $rc"
    if [ "$rc" -ne 0 ] && [ "$first_rc" -eq 0 ]; then first_rc=$rc; fi
    tps=${m%%$'\t'*}
    if [ "$tps" = - ] || python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) * float(sys.argv[3]) / 100 else 1)' "$tps" "$rate" "$STOP_PCT"; then
      short=1
    fi
  done
  if [ "$short" -eq 1 ]; then
    log "rate $rate was not delivered by every scenario: the ramp stops here"
    break
  fi
done
cat "$SUMMARY"
exit "$first_rc"
