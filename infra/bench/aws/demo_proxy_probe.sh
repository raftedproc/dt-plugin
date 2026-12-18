#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: sudo demo_proxy_probe.sh SOURCE_IP [PROXY_IP]

Runs on the demo client. For every rate in RATES it runs the demo write workload
(sysbench oltp_write_only, the settings of /etc/cdc-demo/oltp.sysbench) once through
ProxySQL and once straight to the source, alternating the order, and prints one row per run:
rate, path, tx/s, p95 ms, busy cores of the client, busiest ProxySQL thread in % of a core
(ProxySQL on this host only), busy cores of ProxySQL. Rate 0 means unlimited.

Environment: RATES (default "2000 5000 8000 0"), DURATION (60), WARMUP (10), THREADS (16),
TABLES (8), TABLE_SIZE (10000000), CONFIG (/etc/cdc-demo/oltp.sysbench), PROXY_PORT (6033).
USAGE
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
SRC=$1
PROXY_IP=${2:-}
RATES=${RATES:-2000 5000 8000 0}
DURATION=${DURATION:-60}
WARMUP=${WARMUP:-10}
THREADS=${THREADS:-16}
TABLES=${TABLES:-8}
TABLE_SIZE=${TABLE_SIZE:-10000000}
CONFIG=${CONFIG:-/etc/cdc-demo/oltp.sysbench}
PROXY_PORT=${PROXY_PORT:-6033}

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
sed "s/^mysql-host=.*/mysql-host=$SRC/; s/^mysql-port=.*/mysql-port=3306/" "$CONFIG" > "$work/direct.cfg"
if [ -n "$PROXY_IP" ]; then
  sed "s/^mysql-host=.*/mysql-host=$PROXY_IP/; s/^mysql-port=.*/mysql-port=$PROXY_PORT/" "$CONFIG" > "$work/proxy.cfg"
else
  cp "$CONFIG" "$work/proxy.cfg"
fi

proxy_pid() {
  local best='' most=0 p n
  for p in $(pgrep -x proxysql || true); do
    n=$(ls "/proc/$p/task" 2>/dev/null | wc -l)
    if [ "$n" -gt "$most" ]; then most=$n; best=$p; fi
  done
  echo "$best"
}

snapshot() {
  local pid=$1 out=$2 t s
  head -1 /proc/stat > "$out"
  if [ -n "$pid" ]; then
    for t in /proc/"$pid"/task/*; do
      s=$(cat "$t/stat" 2>/dev/null) || continue
      s=${s##*) }
      set -- $s
      echo "thread ${t##*/} $(cat "$t/comm") $(( ${12} + ${13} ))" >> "$out"
    done
  fi
}

load() {
  python3 - "$1" "$2" "$3" <<'PY'
import os, sys
a, b, secs = sys.argv[1], sys.argv[2], float(sys.argv[3])
clk = os.sysconf("SC_CLK_TCK")
def parse(p):
    cpu, threads = None, {}
    for line in open(p):
        f = line.split()
        if f[0] == "cpu":
            v = list(map(int, f[1:]))
            cpu = (sum(v), v[3] + v[4])
        elif f[0] == "thread" and len(f) == 4:
            threads[f[1]] = (f[2], int(f[3]))
    return cpu, threads
(ca, ta), (cb, tb) = parse(a), parse(b)
total, idle = cb[0] - ca[0], cb[1] - ca[1]
cores = os.cpu_count()
busy = (total - idle) / total * cores if total > 0 else 0
keys = [k for k in tb if k in ta and tb[k][0].startswith(("MySQLWorker", "MySQLIdle"))]
if keys:
    d = [tb[k][1] - ta[k][1] for k in keys]
    print(f"{busy:.2f}\t{100.0 * max(d) / clk / secs:.0f}\t{sum(d) / clk / secs:.2f}")
else:
    print(f"{busy:.2f}\t-\t-")
PY
}

run_one() {
  local rate=$1 path=$2 pid log t0 t1
  pid=
  if [ "$path" = proxy ] && [ -z "$PROXY_IP" ]; then pid=$(proxy_pid); fi
  log=$work/$path-$rate.log
  sysbench oltp_write_only --config-file="$work/$path.cfg" --db-driver=mysql --mysql-ssl=off \
    --mysql-ignore-errors=1213,1020,1062 --tables="$TABLES" --table-size="$TABLE_SIZE" \
    --threads="$THREADS" --rate="$rate" --time=$((WARMUP + DURATION)) \
    --report-interval=5 --percentile=95 run > "$log" 2>&1 &
  local sb=$!
  sleep "$WARMUP"
  snapshot "$pid" "$work/a"
  t0=$(date +%s.%N)
  sleep "$DURATION"
  snapshot "$pid" "$work/b"
  t1=$(date +%s.%N)
  wait "$sb" || true
  local tps p95
  tps=$(awk -v w="$WARMUP" '/^\[ [0-9]+s \] thds:/ {s = $2 + 0; if (s > w) {n++; sum += $7}} END {if (n) printf "%.1f", sum / n}' "$log")
  p95=$(awk -v w="$WARMUP" '/^\[ [0-9]+s \] thds:/ {s = $2 + 0; if (s > w) print $14}' "$log" | sort -n | awk '{v[NR] = $1} END {if (NR) print v[int((NR + 1) / 2)]}')
  printf '%s\t%s\t%s\t%s\t%s\n' "$rate" "$path" "${tps:--}" "${p95:--}" "$(load "$work/a" "$work/b" "$(awk -v a="$t0" -v b="$t1" 'BEGIN {print b - a}')")"
}

printf 'rate\tpath\ttps\tp95_ms\tclient_busy_cores\tproxy_busiest_thread_pct\tproxy_busy_cores\n'
i=0
for rate in $RATES; do
  if [ $((i % 2)) -eq 0 ]; then order="proxy direct"; else order="direct proxy"; fi
  for path in $order; do run_one "$rate" "$path"; done
  i=$((i + 1))
done
