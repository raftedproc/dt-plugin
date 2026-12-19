#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/out"
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

make_run() {
  local dir=$1 variant=$2 block=$3 run=$4 hold_from=$5 hold_to=$6 error_at=$7 cdc_phase=$8
  mkdir -p "$dir/client/x" "$dir/replica/x"
  python3 -I - "$dir" "$variant" "$block" "$run" "$hold_from" "$hold_to" "$error_at" "$cdc_phase" <<'PY'
import json, os, sys
d, variant, block, run, hold_from, hold_to, error_at, phase = sys.argv[1:]
block, run, hold_from, hold_to, error_at = int(block), int(run), int(hold_from), int(hold_to), int(error_at)
start, end = 1000, 1300
with open(os.path.join(d, "client/x/ch.times"), "w") as f:
    f.write("start %d\nend %d\n" % (start, end))
applied = 0
with open(os.path.join(d, "replica/x/cdc.jsonl"), "w") as f:
    for t in range(990, 1320, 5):
        if not (hold_from <= t - start < hold_to):
            applied += 100
        state = "ERROR" if error_at >= 0 and t - start >= error_at else "RUNNING"
        f.write(json.dumps({"t": t + 0.5, "tmp_kb": 1048576 * (2 if variant == "A" else 1), "db_bytes": 5 << 30,
                            "s": {"Duckdb_cdc_applied": str(applied), "Duckdb_cdc_received": str(applied),
                                  "Duckdb_cdc_state": state, "Duckdb_cdc_applied_commit_timestamp": str(t - 3),
                                  "Duckdb_cdc_error": "Out of Memory Error: max_temp_directory_size" if state == "ERROR" else ""}}) + "\n")
with open(os.path.join(d, "replica/x/sampler.log"), "w") as f:
    f.write("1000 start\n1100 gdb start n=1 still_s=20.0 file=gdb_1100.txt\n1104 gdb end n=1 rc=0 seconds=4.0\n1310 stop\n")
with open(os.path.join(d, "replica/x/gdb_1100.txt"), "w") as f:
    f.write("Thread 2 (LWP 1):\n#0 EvictBlocks\nThread 1 (LWP 2):\n#0 poll\n")
with open(os.path.join(d, "client/x/ch.out"), "w") as f:
    f.write("1030 [Current] NEW_ORDER - Takes(s): 30.0, Count: 3000, TPM: 6000.0\n")
    f.write("1100 [2026-12-19 08:29:56] execute run failed, err execute query q5 failed Error 1296 (HY000): Got error 122 'Out of Memory Error: failed to offload data block of size 256.0 KiB (99.9 MiB/100.0 MiB used).\n")
    f.write("1100 This limit was set by the 'max_temp_directory_size' setting.\n")
    f.write("1100 By default, this setting utilizes the availa' from DuckDB\n")
    f.write("1200 [2026-12-19 08:29:57] execute run failed, err execute query q15 failed Error 1146 (42S02): Table 'cdc_bench.revenue1' doesn't exist\n")
    f.write("1300 [Summary] Q5     - Count: 10, Sum(ms): 900.0, Avg(ms): 90.0\n")
    f.write("1300 [Summary] Q15_ERR - Count: 1, Sum(ms): 1.0, Avg(ms): 1.0\n")
    f.write("1300 [Summary] NEW_ORDER - Takes(s): 300.0, Count: 30000, TPM: 6000.0\n")
    f.write("1300 tpmC: 6000.0, tpmTotal: 13000.0, efficiency: 100.0%\n")
json.dump({"label": "x", "variant": variant, "block": block, "run": run, "order": (block - 1) * 2 + run,
           "cap_bytes": 0 if variant == "A" else 6442450944, "settings": {}, "interval_s": 5, "stall_s": 60,
           "catchup_ok": not phase, "cdc_error": bool(phase), "cdc_error_phase": phase, "cdc_error_message": "",
           "warehouses": 100, "tp_threads": 64, "ap_threads": 4, "warmup_s": 60, "measure_s": 300},
          open(os.path.join(d, "context.json"), "w"))
PY
}

field() { python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])); [v := v[int(k)] if isinstance(v, list) else v[k] for k in sys.argv[2:]]; print(v)' "$@"; }

make_run "$tmp/a1" A 1 1 100 180 -1 ""
python3 -I "$here/spill_run.py" --dir "$tmp/a1" --label a1 --out "$tmp/out/spill_A_b1_r1.json" > /dev/null && pass "spill_run accepts a complete run" || fail "spill_run rejected a complete run"
j=$tmp/out/spill_A_b1_r1.json
[ "$(field "$j" stall)" = True ] && [ "$(field "$j" longest_still_s)" = 80.0 ] && pass "an 80 s still stretch is a stall at 60 s" || fail "stall detection: stall=$(field "$j" stall) longest=$(field "$j" longest_still_s)"
[ "$(field "$j" query_errors)" = 2 ] && [ "$(field "$j" query_errors_max_temp)" = 1 ] && pass "errors while reading results count, and the cap error on a continuation line is classified" || fail "query errors: $(field "$j" query_errors) max_temp $(field "$j" query_errors_max_temp)"
[ "$(field "$j" queries)" = 11 ] && [ "$(field "$j" per_query q5 errors)" = 1 ] && pass "query attempts come from the go-tpc summary, errors from its log" || fail "queries $(field "$j" queries)"
[ "$(field "$j" gdb_in_window)" = 1 ] && [ "$(field "$j" gdb_snapshots 0 threads)" = 2 ] && [ "$(field "$j" gdb_snapshots 0 evict_frames)" = 1 ] && pass "gdb snapshots are counted with their threads and eviction frames" || fail "gdb snapshot fields"
[ "$(field "$j" tpmc)" = 6000.0 ] && [ "$(field "$j" cdc_error)" = False ] && pass "tpmC is read and no CDC error is reported" || fail "tpmc or cdc_error"
[ -f "$j" ] && ! grep -q '"error"' "$j" && pass "a complete run carries no error key" || fail "a complete run carries an error key"

make_run "$tmp/b1" B 2 1 0 0 120 window
python3 -I "$here/spill_run.py" --dir "$tmp/b1" --label b1 --out "$tmp/out/spill_B_b2_r1.json" > /dev/null && pass "a CDC error in the window is an outcome, not a failed measurement" || fail "spill_run failed on a CDC error run"
j=$tmp/out/spill_B_b2_r1.json
[ "$(field "$j" cdc_error)" = True ] && [ "$(field "$j" stall)" = False ] && [ "$(field "$j" cdc_error_at_s)" = 120.5 ] && pass "the CDC error is dated and the stalled time after it is not a stall" || fail "cdc error fields: $(field "$j" cdc_error) $(field "$j" stall) $(field "$j" cdc_error_at_s)"
[ -f "$j" ] && ! grep -q '"error"' "$j" && pass "a CDC error run carries no error key" || fail "a CDC error run carries an error key"

make_run "$tmp/b2" B 2 2 0 0 -1 ""
rm "$tmp/b2/client/x/ch.times"
python3 -I "$here/spill_run.py" --dir "$tmp/b2" --label b2 --out "$tmp/out/spill_B_b2_r2.json" > /dev/null && rc=0 || rc=$?
[ "$rc" = 3 ] && grep -q '"error"' "$tmp/out/spill_B_b2_r2.json" && pass "a run without its window exits 3 with an error key" || fail "missing window: rc=$rc"

mkdir -p "$tmp/out/spill-b3-B-a2"
make_run "$tmp/b3" B 3 1 0 0 -1 ""
python3 -I "$here/spill_run.py" --dir "$tmp/b3" --label b3 --out "$tmp/out/spill_B_b3_r1.json" > /dev/null
cp "$tmp/out/spill_B_b3_r1.json" "$tmp/out/spill-b3-B-a2/spill_B_b3_r1.json"
python3 -I "$here/spill_summary.py" --out "$tmp/sum" "$tmp/out" > "$tmp/sum.txt" && pass "spill_summary runs" || fail "spill_summary failed"
s=$tmp/sum/summary.json
[ "$(field "$s" variants A runs)" = 1 ] && [ "$(field "$s" variants B runs)" = 2 ] && [ "$(field "$s" variants B excluded)" = 1 ] && pass "runs with an error are excluded and a later attempt replaces an earlier one" || fail "summary counts: $(cat "$tmp/sum.txt")"
[ "$(field "$s" variants B stall_or_cdc_error)" = 1 ] && [ "$(field "$s" variants B clean_runs)" = 1 ] && pass "a CDC error counts as replication stopped and leaves the stall-only test" || fail "summary outcome counts"
grep -q "p = 0.6667" "$tmp/sum.txt" && pass "the summary prints the Fisher p value" || fail "no p value: $(cat "$tmp/sum.txt")"

python3 -I - "$here/spill_summary.py" <<'PY' && pass "one-sided Fisher matches the reference values" || fail "Fisher reference values"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("s", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
for args, want in (((4, 8, 0, 6), 0.0699), ((4, 8, 0, 8), 0.0385), ((3, 8, 0, 8), 0.1), ((0, 8, 0, 8), 1.0)):
    got = round(m.fisher_greater(*args), 4)
    assert got == want, (args, got, want)
PY

if [ "$FAILED" -eq 0 ]; then echo "== OK: spill series checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
