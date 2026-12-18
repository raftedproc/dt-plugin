#!/bin/bash
# Toggle series: for every plugin experiment toggle, alternate a baseline run and
# a run with the toggle ON, inside one time window, so drift and background load
# hit both arms. Writes a TSV with per-run values and medians.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PREFIX=${PREFIX:-toggle}
RUNS=${RUNS:-3}
FILL=${FILL:-30}
FILL_RATE=${FILL_RATE:-0}
TABLE_SIZE=${TABLE_SIZE:-1000001}
TABLES=${TABLES:-8}
THREADS=${THREADS:-8}
ONLY=${ONLY:-}
SETTLE=${SETTLE:-}
ARTIFACTS=${ARTIFACTS:-${BENCH_ARTIFACTS_ROOT:-local/artifacts/bench}}

NAMES=(
  duckdb_cdc_exp_key_arena
  duckdb_cdc_exp_dedup_batch
  duckdb_cdc_exp_crc32_hw
  duckdb_cdc_exp_count_single_pass
  duckdb_cdc_exp_known_once
  duckdb_cdc_exp_read_ahead
)

metric_of() {
  local dir=$1
  [ -f "$dir/summary.csv" ] || return 1
  python3 - "$dir" <<'PY'
import csv, json, sys, os
d = sys.argv[1]
meta = json.load(open(os.path.join(d, "meta.json"))) if os.path.exists(os.path.join(d, "meta.json")) else {}
if meta.get("status") != "ok":
    sys.exit(1)
for row in csv.DictReader(open(os.path.join(d, "summary.csv"), encoding="utf-8")):
    if row["window"] == "drain" and row["metric"] == "applied_per_s" and row["stat"] == "mean" and row["value"]:
        print(row["value"])
        sys.exit(0)
sys.exit(1)
PY
}
median() {
  python3 -c 'import statistics,sys; v=[float(x) for x in sys.argv[1:] if x]; print(round(statistics.median(v),1) if v else "nan")' "$@"
}

out="$ARTIFACTS/series-$PREFIX"
mkdir -p "$out"
printf "toggle\tbody\ttoggle\tbody_median\ttoggle_median\tratio\n" > "$out/series.tsv"

rm -f "$out/failed"
run_arm() { # label [--set NAME=ON]
  local label=$1 settle=()
  shift
  if [ -n "$SETTLE" ]; then settle=(--settle-timeout "$SETTLE"); fi
  if ! bash bench/run_cdc_apply.sh --scenario drain --runs 1 --fill-seconds "$FILL" --fill-rate "$FILL_RATE" \
    --table-size "$TABLE_SIZE" --tables "$TABLES" --threads "$THREADS" ${settle[@]+"${settle[@]}"} "$@" --label "$label" \
    > "${TMPDIR:-/tmp}/$label.log" 2>&1; then
    echo "[$(date +%H:%M:%S)] FAILED run $label (log ${TMPDIR:-/tmp}/$label.log)" >&2
    echo "$label" >> "$out/failed"
    return 1
  fi
  metric_of "$ARTIFACTS/$label/run-1" || {
    echo "[$(date +%H:%M:%S)] INVALID run $label: no drain metric or status is not ok" >&2
    echo "$label" >> "$out/failed"
    return 1
  }
}

for name in "${NAMES[@]}"; do
  if [ -n "$ONLY" ] && [ "$name" != "$ONLY" ]; then continue; fi
  body=(); on=(); base_sets=(); on_sets=()
  for other in "${NAMES[@]}"; do
    base_sets+=(--set "$other=OFF")
    if [ "$other" = "$name" ]; then on_sets+=(--set "$other=ON"); else on_sets+=(--set "$other=OFF"); fi
  done
  for run in $(seq 1 "$RUNS"); do
    blabel="$PREFIX-$name-base-$run"; olabel="$PREFIX-$name-on-$run"
    if [ $((run % 2)) -eq 1 ]; then
      v=$(run_arm "$blabel" "${base_sets[@]}") || v=""; body+=("$v")
      v=$(run_arm "$olabel" "${on_sets[@]}") || v=""; on+=("$v")
    else
      v=$(run_arm "$olabel" "${on_sets[@]}") || v=""; on+=("$v")
      v=$(run_arm "$blabel" "${base_sets[@]}") || v=""; body+=("$v")
    fi
  done
  bm=$(median "${body[@]}"); om=$(median "${on[@]}")
  ratio=$(python3 -c 'import sys; b=float(sys.argv[1]); o=float(sys.argv[2]); print(round(o/b,3) if b else "nan")' "$bm" "$om")
  printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$name" "${body[*]}" "${on[*]}" "$bm" "$om" "$ratio" >> "$out/series.tsv"
  echo "[$(date +%H:%M:%S)] $name base=$bm on=$om ratio=$ratio"
done
echo "series: $out/series.tsv"
cat "$out/series.tsv"
if [ -s "$out/failed" ]; then
  echo "series has $(wc -l < "$out/failed" | tr -d " ") failed or invalid runs: the medians above skip them" >&2
  exit 3
fi
