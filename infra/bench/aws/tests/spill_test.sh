#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/out" "$tmp/other"
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
check() {
  local msg=$1
  shift
  if "$@"; then pass "$msg"; else fail "$msg"; fi
}

make_run() {
  python3 -I - "$@" <<'PY'
import json, os, sys
d = sys.argv[1]
spec = json.loads(sys.argv[2])
variant, block, run = spec["variant"], spec["block"], spec["run"]
hold = spec.get("hold", [0, 0])
error_at = spec.get("error_at")
pause = spec.get("pause")
window = spec.get("window", True)
os.makedirs(os.path.join(d, "client/x"), exist_ok=True)
os.makedirs(os.path.join(d, "replica/x"), exist_ok=True)
start, end = 1000, 1300
if window:
    with open(os.path.join(d, "client/x/ch.times"), "w") as f:
        f.write("start %d\nend %d\n" % (start, end))
applied = 0
received = 0
idle_from = spec.get("idle_from")
freeze = spec.get("freeze", [0, 0])
with open(os.path.join(d, "replica/x/cdc.jsonl"), "w") as f:
    for t in range(960, 1400, 5):
        rel = t - start
        if pause and pause[0] <= rel < pause[1]:
            f.write(json.dumps({"t": t + 0.5, "err": "status query timed out"}) + "\n")
            continue
        if (idle_from is None or rel < idle_from) and not (freeze[0] <= rel < freeze[1]):
            received += 100
        if not (hold[0] <= rel < hold[1]):
            applied = received
        state = "ERROR" if error_at is not None and rel >= error_at else "RUNNING"
        f.write(json.dumps({"t": t + 0.5, "tmp_kb": 1048576 + rel, "db_bytes": 5 << 30,
                            "s": {"Duckdb_cdc_applied": str(applied), "Duckdb_cdc_received": str(received),
                                  "Duckdb_cdc_state": state, "Duckdb_cdc_applied_commit_timestamp": str(t - 3),
                                  "Duckdb_cdc_error": "Out of Memory Error: failed to offload data block of size 64.0 KiB (6.0 GiB/6.0 GiB used)." if state == "ERROR" else ""}}) + "\n")
with open(os.path.join(d, "replica/x/sampler.log"), "w") as f:
    f.write("960 start\n")
    if pause:
        f.write("%d gdb start n=1 still_s=60.0 file=gdb_1.txt\n%d gdb end n=1 rc=0 seconds=%d\n" % (start + pause[0], start + pause[1], pause[1] - pause[0]))
    f.write("1395 stop\n")
with open(os.path.join(d, "replica/x/gdb_1.txt"), "w") as f:
    f.write("Thread 2 (LWP 1):\n#0 EvictBlocks\nThread 1 (LWP 2):\n#0 poll\n")
if window:
    with open(os.path.join(d, "client/x/ch.out"), "w") as f:
        quiet = spec.get("no_writes", [0, 0])
        for tl in range(start + 5, end + 1, 5):
            n = 0 if quiet[0] < tl - start <= quiet[1] else 250
            f.write("%d [Current] NEW_ORDER - Takes(s): 5.0, Count: %d, TPM: %.1f\n" % (tl, n, n * 12.0))
        f.write("1100 [2026-12-19 08:29:56] execute run failed, err execute query q5 failed Error 1296 (HY000): Got error 122 'Out of Memory Error: failed to offload data block of size 256.0 KiB (99.9 MiB/100.0 MiB used).\n")
        f.write("1100 This limit was set by the 'max_temp_directory_size' setting.\n")
        f.write("1100 By default, this setting utilizes the availa' from DuckDB\n")
        f.write("1200 [2026-12-19 08:29:57] execute run failed, err execute query q15 failed Error 1146 (42S02): Table 'cdc_bench.revenue1' doesn't exist\n")
        f.write("1300 [Summary] Q5     - Count: 10, Sum(ms): 900.0, Avg(ms): 90.0\n")
        f.write("1300 [Summary] Q15_ERR - Count: 1, Sum(ms): 1.0, Avg(ms): 1.0\n")
        f.write("1300 [Summary] NEW_ORDER - Takes(s): 300.0, Count: 30000, TPM: 6000.0\n")
        f.write("1300 tpmC: 6000.0, tpmTotal: 13000.0, efficiency: 100.0%\n")
ctx = {"label": "x", "variant": variant, "block": block, "run": run, "order": (block - 1) * 2 + run,
       "stand_id": spec.get("stand", "stand1"), "prefix": "spill",
       "cap_bytes": 0 if variant == "A" else 6442450944, "settings": {}, "interval_s": 5, "stall_s": 60,
       "window_ran": spec.get("window_ran", window), "catchup_ok": True,
       "catchup_timeout": bool(spec.get("catchup_timeout")), "catchup_timeout_phase": spec.get("catchup_timeout", ""),
       "driver_problem": "", "cdc_error": error_at is not None, "cdc_error_detected": "", "cdc_error_message": "",
       "warehouses": 100, "tp_threads": 64, "ap_threads": 4, "warmup_s": 60, "measure_s": 300}
json.dump(ctx, open(os.path.join(d, "context.json"), "w"))
PY
}

field() { python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])); [v := v[int(k)] if isinstance(v, list) else v[k] for k in sys.argv[2:]]; print(v)' "$@"; }
is() { [ "$(field "$1" "${@:3}")" = "$2" ]; }
analyse() { python3 -I "$here/spill_run.py" --dir "$tmp/$1" --label "$1" --out "$2" > /dev/null; }
no_error_key() { [ -f "$1" ] && ! grep -q '"error"' "$1"; }

make_run "$tmp/a1" '{"variant": "A", "block": 1, "run": 1, "hold": [100, 185], "pause": [120, 150]}'
j=$tmp/out/spill_A_b1_r1.json
check "spill_run accepts a complete run" analyse a1 "$j"
check "a still stretch of 85 s with a 30 s gdb pause is not a stall, raw it is" is "$j" False stall
check "the raw still stretch is kept as the secondary metric" is "$j" True stall_raw
check "the corrected still stretch subtracts the gdb pause" is "$j" 55.0 longest_still_s
check "missing samples during a gdb pause do not fail the coverage check" no_error_key "$j"
check "the gdb pause is reported" is "$j" 30.0 gdb_pause_s_in_window
check "errors while reading results count" is "$j" 2 query_errors
check "the cap error on a continuation line is classified" is "$j" 1 query_errors_max_temp
check "the effective cap is read from the cap error" is "$j" 104857600.0 cap_effective_bytes
check "query attempts come from the go-tpc summary" is "$j" 11 queries
check "the temporary directory at window start is recorded" is "$j" 1048571 tmp_kb_at_window_start
check "gdb snapshots are counted with their threads" is "$j" 2 gdb_snapshots 0 threads
check "tpmC is read" is "$j" 6000.0 tpmc

make_run "$tmp/a2" '{"variant": "A", "block": 1, "run": 2, "hold": [260, 345]}'
j=$tmp/out/spill_A_b1_r2.json
analyse a2 "$j" || true
check "a still stretch open at window end continues to the next change" is "$j" 85.0 longest_still_s
check "that stretch is a stall and the run stopped" is "$j" True stopped

make_run "$tmp/a3" '{"variant": "A", "block": 1, "run": 3, "idle_from": 300}'
j=$tmp/out/spill_A_b1_r3.json
analyse a3 "$j" || true
check "flat counters with nothing to apply after the writers stopped are not a stall" is "$j" False stall

make_run "$tmp/a4" '{"variant": "A", "block": 1, "run": 4, "freeze": [150, 230]}'
j=$tmp/out/spill_A_b1_r4.json
analyse a4 "$j" || true
check "a stuck receiver (received equal to applied, both flat) while the writers run is a stall" is "$j" True stall
check "the stuck receiver stretch lasts 80 s" is "$j" 80.0 longest_still_s
check "writing is judged from the go-tpc NEW_ORDER intervals" is "$j" new_order writer_signal
check "NEW_ORDER during the longest still stretch is reported" is "$j" 4250 new_order_during_longest_still

mkdir -p "$tmp/extra"
make_run "$tmp/a5" '{"variant": "A", "block": 1, "run": 5, "freeze": [150, 230], "no_writes": [150, 230]}'
j=$tmp/extra/a5.json
analyse a5 "$j" || true
check "flat counters inside the window while go-tpc commits no NEW_ORDER are not a stall" is "$j" False stall

make_run "$tmp/b1" '{"variant": "B", "block": 2, "run": 1, "error_at": 120}'
j=$tmp/out/spill_B_b2_r1.json
check "a CDC error in the window is an outcome, not a failed measurement" analyse b1 "$j"
check "a CDC error at 120 s is in the window" is "$j" window cdc_error_phase
check "a CDC error in the window stops the run" is "$j" True stopped
check "the effective cap of the CDC error is parsed" is "$j" 6442450944.0 cap_effective_bytes
check "a CDC error run carries no error key" no_error_key "$j"

make_run "$tmp/b2" '{"variant": "B", "block": 2, "run": 2, "error_at": 320}'
j=$tmp/out/spill_B_b2_r2.json
analyse b2 "$j" || true
check "a CDC error after the window end is classified after_window" is "$j" after_window cdc_error_phase
check "a CDC error after the window does not stop the run" is "$j" False stopped

make_run "$tmp/b3" '{"variant": "B", "block": 3, "run": 1, "catchup_timeout": "after_window", "hold": [290, 1000], "idle_from": 300}'
j=$tmp/out/spill_B_b3_r1.json
analyse b3 "$j" || true
check "a catch-up timeout with the applied counter still is stalled" is "$j" stalled catchup_outcome
check "a stalled catch-up after the window stops the run" is "$j" True stopped
check "a catch-up timeout run carries no error key" no_error_key "$j"

make_run "$tmp/b6" '{"variant": "B", "block": 3, "run": 3, "catchup_timeout": "after_window"}'
j=$tmp/out/spill_B_b3_r3.json
analyse b6 "$j" || true
check "a catch-up timeout while the counters advance is slow" is "$j" slow catchup_outcome
check "a slow catch-up does not stop the run" is "$j" False stopped

make_run "$tmp/b7" '{"variant": "B", "block": 3, "run": 4, "catchup_timeout": "after_window", "idle_from": 330}'
j=$tmp/extra/b7.json
analyse b7 "$j" || true
check "a catch-up timeout whose counters stopped for the last stall_s seconds is stalled" is "$j" stalled catchup_outcome

make_run "$tmp/b4" '{"variant": "B", "block": 3, "run": 2, "error_at": -20, "window": false}'
j=$tmp/out/spill_B_b3_r2.json
analyse b4 "$j" || true
check "a CDC error in the warmup is classified warmup" is "$j" warmup cdc_error_phase
check "a run without a window is not measured" is "$j" False measured
check "a warmup CDC error carries no error key" no_error_key "$j"

make_run "$tmp/b5" '{"variant": "B", "block": 4, "run": 1, "window": false, "window_ran": true}'
rc=0
analyse b5 "$tmp/out/spill_B_b4_r1.json" || rc=$?
check "a window that ran without its times exits 3 with an error key" bash -c "[ $rc = 3 ] && grep -q '\"error\"' '$tmp/out/spill_B_b4_r1.json'"

make_run "$tmp/z1" '{"variant": "B", "block": 9, "run": 1, "hold": [100, 300], "stand": "stand0"}'
analyse z1 "$tmp/other/spill_B_b9_r1.json" || true

mkdir -p "$tmp/out/spill-b3-B-a2"
cp "$tmp/out/spill_B_b3_r1.json" "$tmp/out/spill-b3-B-a2/spill_B_b3_r1.json"
check "spill_summary runs" bash -c "python3 -I '$here/spill_summary.py' --stand-id stand1 --out '$tmp/sum' '$tmp/out' '$tmp/other' > '$tmp/sum.txt'"
s=$tmp/sum/summary.json
check "runs of another stand are ignored" bash -c "[ \"\$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))[\"ignored_other_stands\"]))' '$s')\" = 1 ]"
check "measured runs per variant exclude the warmup error and the broken run" bash -c "[ \"\$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[\"variants\"]; print(v[\"A\"][\"runs\"], v[\"B\"][\"runs\"], v[\"B\"][\"excluded\"], v[\"B\"][\"not_measured\"])' '$s')\" = '4 4 1 1' ]"
check "stopped counts the stall, the CDC error in the window and the catch-up timeout" bash -c "[ \"\$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[\"variants\"]; print(v[\"A\"][\"stopped\"], v[\"B\"][\"stopped\"], v[\"B\"][\"cdc_errors_warmup\"], v[\"B\"][\"cdc_errors_after_window\"], v[\"B\"][\"catchup_slow\"])' '$s')\" = '2 2 1 1 1' ]"
check "a block is stopped when any of its runs stopped" bash -c "[ \"\$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[\"variants\"]; print(v[\"A\"][\"blocks_stopped\"], v[\"A\"][\"blocks\"], v[\"B\"][\"blocks_stopped\"], v[\"B\"][\"blocks\"])' '$s')\" = '1 1 2 2' ]"
check "the summary prints the run and block level Fisher tests" bash -c "grep -q 'one-sided Fisher exact test that A stops more often than B: p = ' '$tmp/sum.txt' && grep -q 'Blocks with at least one stopped run' '$tmp/sum.txt'"
check "a later attempt replaces an earlier one" grep -q 'Superseded by a later attempt' "$tmp/sum.txt"

check "one-sided Fisher matches the reference values" python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("s", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
for args, want in (((4, 8, 0, 6), 0.0699), ((4, 8, 0, 8), 0.0385), ((3, 8, 0, 8), 0.1), ((0, 8, 0, 8), 1.0)):
    got = round(m.fisher_greater(*args), 4)
    assert got == want, (args, got, want)
' "$here/spill_summary.py"

steps_fit() {
  local line tmo envs kind worst ok=0 vars v
  while IFS= read -r line; do
    case $line in *spill_series.sh*' load'* | *spill_series.sh*' block '*) ;; *) continue ;; esac
    tmo=$(printf '%s\n' "$line" | sed -n 's/.*timeout=\([0-9]*\).*/\1/p')
    envs=$(printf '%s\n' "$line" | cut -d'|' -f6 | sed 's/bench\/aws\/spill_series.sh.*//' | tr ' ' '\n' | grep -E '^[A-Z_0-9]+=[0-9A-Za-z]+$' || true)
    case $line in *' load'*) kind=load ;; *) kind=block ;; esac
    vars=()
    while IFS= read -r v; do [ -n "$v" ] && vars+=("$v"); done <<< "$envs"
    worst=$(env ${vars[@]+"${vars[@]}"} bash "$here/spill_series.sh" x y worst "$kind")
    if [ "$tmo" -lt "$worst" ]; then echo "step $(printf '%s' "$line" | cut -d'|' -f1): timeout $tmo min < worst case $worst min"; ok=1; fi
  done < "$here/campaign/s2s.steps"
  return "$ok"
}
check "every s2s step timeout covers the worst case of its load or block" steps_fit

refused() { ! "$@"; }
series_fn() { sed -n "/^$1() {/,/^}\$/p" "$here/spill_series.sh"; }
lifetime() {
  local up=$1 hours=$2
  mkdir -p "$tmp/life/bench/x"
  rm -f "$tmp/life/stand.env"
  [ "$up" = none ] || printf 'SHAPE=s2s\nUP_AT=%s\nPLACEMENT=client\n' "$up" > "$tmp/life/stand.env"
  (
    eval "log() { :; }; $(series_fn lifetime_allows)"
    export OUT=$tmp/life/bench/x RUN_WORST_S=8220 LIFETIME_MARGIN_S=1500 CDC_BENCH_MAX_HOURS=$hours
    lifetime_allows
  )
}
now=$(date +%s)
check "the lifetime gate lets a run start on a fresh stand" lifetime "$now" 10
check "the lifetime gate refuses a run that would end after the stand's lifetime minus the margin" refused lifetime $(( now - 8 * 3600 )) 10
check "the lifetime gate does not block without stand.env" lifetime none 10
check "the lifetime gate does not block without a whole number of hours" lifetime "$now" ""
recover() { ( eval "$(series_fn recover_needed)"; recover_needed "$@" ); }
check "leftover queries after the quiet wait trigger a replica restart" recover "" "" "" 3
check "an unknown leftover count (-1) triggers a replica restart" recover "" "" "" -1
check "a clean run with no leftover queries needs no restart" refused recover "" "" "" 0
in_run_one() { grep -qF "$1" <<< "$(series_fn run_one)"; }
check "run_one checks the lifetime before each run" in_run_one 'if ! lifetime_allows; then'
check "run_one restarts the replica on leftover queries" in_run_one "if recover_needed \"\$cdc_phase\" \"\$catchup_timeout\" \"\$driver_problem\" \"\$leftover\"; then"
check "the restart command runs without a controller-side timeout" sh -c "! grep -q 'timeout .*REPLICA_RESTART_CMD' '$here/spill_series.sh'"

if [ "$FAILED" -eq 0 ]; then echo "== OK: spill series checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
