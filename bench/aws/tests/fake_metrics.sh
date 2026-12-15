#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
WS=$2
CMD=$3
shift 3
dir=$ROOT/local/artifacts/aws/$WS/metrics
mkdir -p "$dir/reports"

case $CMD in
  install | check | export) echo "fake metrics $CMD" ;;
  mark)
    echo "$(date +%s) $*" >> "$dir/marks.log"
    ;;
  report)
    label=$1
    {
      echo "metric,unit,node,samples,p50,p95,p99,max"
      for node in src rep cli; do
        echo "cpu_steal_pct,%,$node,1000,0.1,0.3,0.5,0.8"
        echo "cpu_busy_pct,%,$node,1000,30,45,50,60"
        echo "disk_util_pct,%,$node,1000,20,40,50,60"
      done
    } > "$dir/reports/$label.csv"
    ;;
  *) exit 2 ;;
esac
