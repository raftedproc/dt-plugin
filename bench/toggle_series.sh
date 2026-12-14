#!/bin/bash
# Toggle series: for every plugin experiment toggle, alternate a baseline run and
# a run with the toggle ON, inside one time window, so drift and background load
# hit both arms. Writes a TSV with per-run values and medians.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PREFIX=${PREFIX:-toggle}
RUNS=${RUNS:-3}
FILL=${FILL:-30}
TABLE_SIZE=${TABLE_SIZE:-1000001}
ARTIFACTS=${ARTIFACTS:-local/artifacts/bench}

NAMES=(
  duckdb_cdc_exp_int_key
  duckdb_cdc_exp_sort_keys
  duckdb_cdc_exp_dedup_map
  duckdb_cdc_exp_key_arena
  duckdb_cdc_exp_dedup_batch
  duckdb_cdc_exp_stage_clear_batch
  duckdb_cdc_exp_spool_read_buffer
  duckdb_cdc_exp_key_table_reuse
)

metric_of() { # summary.md -> drain tx/s
  sed -n 's/^| разбор бэклога, tx\/s | \([0-9.]*\) |.*/\1/p' "$1" 2>/dev/null | head -1
}
median() {
  python3 -c 'import statistics,sys; v=[float(x) for x in sys.argv[1:] if x]; print(round(statistics.median(v),1) if v else "nan")' "$@"
}

out="$ARTIFACTS/series-$PREFIX"
mkdir -p "$out"
printf "toggle\tbody\ttoggle\tbody_median\ttoggle_median\tratio\n" > "$out/series.tsv"

for name in "${NAMES[@]}"; do
  body=(); on=()
  for run in $(seq 1 "$RUNS"); do
    blabel="$PREFIX-$name-base-$run"; olabel="$PREFIX-$name-on-$run"
    bash bench/run_cdc_apply.sh --scenario drain --runs 1 --fill-seconds "$FILL" \
      --table-size "$TABLE_SIZE" --label "$blabel" \
      > "${TMPDIR:-/tmp}/$blabel.log" 2>&1 || true
    v=$(metric_of "$ARTIFACTS/$blabel/summary.md"); body+=("${v:-}")
    bash bench/run_cdc_apply.sh --scenario drain --runs 1 --fill-seconds "$FILL" \
      --table-size "$TABLE_SIZE" --set "$name=ON" --label "$olabel" \
      > "${TMPDIR:-/tmp}/$olabel.log" 2>&1 || true
    v=$(metric_of "$ARTIFACTS/$olabel/summary.md"); on+=("${v:-}")
  done
  bm=$(median "${body[@]}"); om=$(median "${on[@]}")
  ratio=$(python3 -c 'import sys; b=float(sys.argv[1]); o=float(sys.argv[2]); print(round(o/b,3) if b else "nan")' "$bm" "$om")
  printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$name" "${body[*]}" "${on[*]}" "$bm" "$om" "$ratio" >> "$out/series.tsv"
  echo "[$(date +%H:%M:%S)] $name base=$bm on=$om ratio=$ratio"
done
echo "series: $out/series.tsv"
cat "$out/series.tsv"
