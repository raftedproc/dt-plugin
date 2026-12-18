#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
WS=$2
CMD=$3
shift 3
dir=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS/metrics
state=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS/stand.env
marks=$dir/marks.log
mkdir -p "$dir/reports"
touch "$marks"

wanted_placement() {
  local v
  v=$(sed -n 's/^PLACEMENT_REQUESTED=//p' "$state" | head -1)
  [ -n "$v" ] || v=$(sed -n 's/^PLACEMENT=//p' "$state" | head -1)
  echo "$v"
}

window_state() {
  awk -F'\t' -v l="$1" '$2==l && $3=="start"{s=1;e=0} $2==l && $3=="end" && s==1 && e==0{e=1} END{ if(!s) print "none"; else if(e) print "closed"; else print "open" }' "$marks"
}

case $CMD in
  install)
    wanted_placement > "$dir/installed_placement"
    echo "fake metrics install for placement $(cat "$dir/installed_placement")"
    ;;
  check)
    [ -f "$dir/installed_placement" ] || { echo "fake metrics: not installed" >&2; exit 1; }
    if [ "$(cat "$dir/installed_placement")" != "$(wanted_placement)" ]; then
      echo "fake metrics: the scrape target is on $(cat "$dir/installed_placement") but ProxySQL runs on $(wanted_placement)" >&2
      exit 1
    fi
    echo "fake metrics check ok"
    ;;
  export) echo "fake metrics export $*" ;;
  mark)
    label=$1
    event=$2
    if [ "$event" = end ] && [ "$(window_state "$label")" != open ]; then
      echo "no open window for $label" >&2
      exit 2
    fi
    printf '%s\t%s\t%s\n' "$(date +%s)" "$label" "$event" >> "$marks"
    echo "marked $label $event"
    ;;
  report)
    label=$1
    {
      echo "metric,unit,node,samples,p50,p95,p99,max"
      for node in src rep cli prx; do
        echo "cpu_steal_pct,%,$node,1000,0.1,0.3,0.5,0.8"
        echo "cpu_busy_pct,%,$node,1000,30,45,50,60"
        echo "disk_util_pct,%,$node,1000,20,40,50,60"
      done
    } > "$dir/reports/$label.csv"
    ;;
  *) exit 2 ;;
esac
