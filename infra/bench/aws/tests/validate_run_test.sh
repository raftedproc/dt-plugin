#!/usr/bin/env bash
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
VALIDATE=${VALIDATE_SCRIPT:-$ROOT/bench/aws/validate_run.py}
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

drain_run() {
  python3 -I - "$@" <<'PY'
import json, sys
path, overrides = sys.argv[1], json.loads(sys.argv[2] if len(sys.argv) > 2 else "{}")
window = {"start_ts": 1000.0, "end_ts": 1017.0, "seconds": 17.0, "cpu_busy_pct": 40.0, "cpu_steal_pct": 0.1, "disk_util_pct": 20.0, "disk": "nvme1n1"}
run = {
    "name": "d_r1", "records": 3000000, "start_ts": 1000.0, "end_ts": 1017.0, "durable_end_ts": 1025.0,
    "secs": 17.0, "durable_secs": 25.0, "samples": 340, "max_poll_gap_s": 0.08, "longest_no_progress_s": 0.3,
    "windows": {"applied": dict(window), "durable": dict(window, end_ts=1025.0, seconds=25.0)},
    "requested": {"duckdb_cdc_exp_key_arena": "ON", "duckdb_cdc_inject_workers": "4"},
    "settings": {"duckdb_cdc_exp_key_arena": "1", "duckdb_cdc_inject_workers": "4"},
}
for key, value in overrides.items():
    if value is None:
        run.pop(key, None)
    elif key.startswith("windows."):
        name, field = key.split(".")[1:]
        run["windows"][name][field] = value
    else:
        run[key] = value
with open(path, "w", encoding="utf-8") as handle:
    json.dump(run, handle)
PY
}

validate() {
  local dir=$1
  shift
  python3 -I "$VALIDATE" --label t --dir "$dir" --out "$tmp/v.json" "$@" > "$tmp/v.txt"
}

verdict() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$tmp/v.json"; }

step() { rm -rf "$tmp/$1"; mkdir -p "$tmp/$1"; echo "$tmp/$1"; }

printf 'metric,unit,node,samples,p50,p95,p99,max\ncpu_steal_pct,%%,rep,600,0.5,5,6,7\ncpu_busy_pct,%%,cli,600,10,99,99,99\ncpu_busy_pct,%%,rep,600,30,60,70,80\ndisk_util_pct,%%,rep,600,95,99,99,99\n' > "$tmp/m.csv"

d=$(step drain)
drain_run "$d/run_1.json"
validate "$d" --require-files 'run_*.json' --metrics-csv "$tmp/m.csv" --roles rep=replica,cli=client --window-sec 600
rc=$?
if [ "$rc" -eq 0 ] && [ "$(verdict)" = valid ] && grep -q 'not gated' "$tmp/v.txt" && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["pauses"][0]["samples"] == 340 and d["pauses"][0]["stall_count"] == 0, d' "$tmp/v.json"; then
  pass "a drain step is gated on its own windows: whole-step client CPU and steal from the fill become notes"
else
  fail "drain step with clean windows (rc $rc): $(cat "$tmp/v.txt")"
fi

drain_run "$d/run_1.json" '{"windows.applied.cpu_steal_pct": 3.5}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'steal on the replica in the applied window' "$tmp/v.txt"; then pass "steal inside the applied window invalidates the run"; else fail "steal in the window: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"windows.durable.disk_util_pct": 97.0}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 0 ] && grep -q 'disk util in the durable window' "$tmp/v.txt"; then pass "a saturated disk in the durable window is reported as io bound"; else fail "disk util in the window: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json"
echo '{"name": "d_r2", "error": "apply did not drain 3000000 records in 3600s"}' > "$d/run_2.json"
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'run_2.json reports an error' "$tmp/v.txt"; then pass "a run JSON with an error invalidates the step although the file exists"; else fail "error in run JSON: $(cat "$tmp/v.txt")"; fi

printf '{"name": "d_r2", "records": ' > "$d/run_2.json"
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'not readable JSON' "$tmp/v.txt"; then pass "a truncated run JSON invalidates the step"; else fail "truncated run JSON: $(cat "$tmp/v.txt")"; fi

echo '[1, 2]' > "$d/run_2.json"
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'not a JSON object' "$tmp/v.txt"; then pass "a run JSON that is not an object invalidates the step"; else fail "non-object run JSON: $(cat "$tmp/v.txt")"; fi
rm -f "$d/run_2.json"

drain_run "$d/run_1.json" '{"windows": null, "start_ts": null}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'lacks start_ts, windows' "$tmp/v.txt"; then pass "a run JSON without measurement windows is missing evidence, not a pass"; else fail "run JSON without windows: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"max_poll_gap_s": 7.5}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'poll gap 7.5 s' "$tmp/v.txt"; then pass "a poll gap above 5 s makes the pause analysis of a drain unreliable"; else fail "poll gap: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"samples": 0}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'no progress samples' "$tmp/v.txt"; then pass "a drain without progress samples is invalid"; else fail "zero samples: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"longest_no_progress_s": 3.4}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 0 ] && python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1]))["pauses"][0]; assert p["stall_count"] == 1 and p["stall_max_s"] == 3.4, p' "$tmp/v.json"; then pass "a drain stall above the threshold is recorded in the pause analysis"; else fail "drain stall: $(cat "$tmp/v.json")"; fi

drain_run "$d/run_1.json" '{"settings": {"duckdb_cdc_exp_key_arena": "OFF", "duckdb_cdc_inject_workers": "4"}}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'duckdb_cdc_exp_key_arena=OFF (requested ON)' "$tmp/v.txt"; then pass "a recorded setting that differs from the request invalidates the run"; else fail "settings mismatch: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"settings": {"duckdb_cdc_exp_key_arena": "ON"}}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'duckdb_cdc_inject_workers=None (requested 4)' "$tmp/v.txt"; then pass "a requested setting missing from the recorded settings invalidates the run"; else fail "setting not recorded: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"requested": {"duckdb_cdc_spool_bytes": "24G", "duckdb_cdc_exp_key_arena": "TRUE"}, "settings": {"duckdb_cdc_spool_bytes": "25769803776", "duckdb_cdc_exp_key_arena": "ON"}}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a size suffix and a boolean spelling in the request match the server's plain values"; else fail "normalised settings: $(cat "$tmp/v.txt")"; fi

drain_run "$d/run_1.json" '{"requested": {"duckdb_cdc_spool_bytes": "24g"}, "settings": {"duckdb_cdc_spool_bytes": "25769803777"}}'
validate "$d" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'duckdb_cdc_spool_bytes=25769803777 (requested 24g)' "$tmp/v.txt"; then pass "a size that differs from the request after normalisation invalidates the run"; else fail "size mismatch: $(cat "$tmp/v.txt")"; fi

c=$(step canary)
drain_run "$c/run_1.json" '{"switches": {"key_arena": {"requested": "ON", "in_effect": "1", "runs": 12}}, "wal_bytes_after_checkpoint": 0}'
validate "$c" --require-files 'run_*.json' --require-metrics 0 --canary 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a canary run whose switches ran and whose WAL is empty after the checkpoint is valid"; else fail "canary valid: $(cat "$tmp/v.txt")"; fi

drain_run "$c/run_1.json" '{"switches": {"crc32_hw": {"requested": "ON", "in_effect": "1", "runs": 0}}, "wal_bytes_after_checkpoint": 0}'
validate "$c" --require-files 'run_*.json' --require-metrics 0 --canary 1
if [ "$?" -eq 10 ] && grep -q 'switches requested ON never ran (crc32_hw)' "$tmp/v.txt"; then pass "a canary switch that never ran stops the campaign"; else fail "canary idle switch: $(cat "$tmp/v.txt")"; fi

drain_run "$c/run_1.json" '{"requested": {"duckdb_cdc_exp_key_arena": "OFF", "duckdb_cdc_exp_read_ahead": "OFF", "duckdb_cdc_exp_crc32_hw": "ON"}, "settings": {"duckdb_cdc_exp_key_arena": "OFF", "duckdb_cdc_exp_read_ahead": "OFF", "duckdb_cdc_exp_crc32_hw": "ON"}, "switches": {"key_arena": {"requested": "OFF", "in_effect": "OFF", "runs": 0}, "read_ahead": {"requested": "OFF", "in_effect": "OFF", "runs": null}, "crc32_hw": {"requested": "ON", "in_effect": "ON", "runs": 40}}, "wal_bytes_after_checkpoint": 0}'
validate "$c" --require-files 'run_*.json' --require-metrics 0 --canary 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a canary switch requested OFF is not expected to run"; else fail "canary switch requested OFF: $(cat "$tmp/v.txt")"; fi

drain_run "$c/run_1.json" '{"requested": {"duckdb_cdc_exp_known_once": "OFF"}, "settings": {"duckdb_cdc_exp_known_once": "ON"}, "switches": {"known_once": {"requested": "OFF", "in_effect": "ON", "runs": 9}}, "wal_bytes_after_checkpoint": 0}'
validate "$c" --require-files 'run_*.json' --require-metrics 0 --canary 1
if [ "$?" -eq 10 ] && grep -q 'duckdb_cdc_exp_known_once=ON (requested OFF)' "$tmp/v.txt"; then pass "a switch requested OFF that the server runs ON by default invalidates the run"; else fail "OFF request left at the ON default: $(cat "$tmp/v.txt")"; fi

drain_run "$c/run_1.json" '{"switches": {}, "wal_bytes_after_checkpoint": 5000000}'
validate "$c" --require-files 'run_*.json' --require-metrics 0 --canary 1
if [ "$?" -eq 10 ] && grep -q '5000000 WAL bytes remain after FORCE CHECKPOINT' "$tmp/v.txt"; then pass "WAL left after the canary checkpoint stops the campaign"; else fail "canary wal: $(cat "$tmp/v.txt")"; fi

drain_run "$c/run_1.json" '{"switches": {"crc32_hw": {"requested": "ON", "in_effect": "1", "runs": 0}}, "wal_bytes_after_checkpoint": 5000000}'
validate "$c" --require-files 'run_*.json' --require-metrics 0
if [ "$?" -eq 0 ]; then pass "outside the canary the switch and WAL checks do not apply"; else fail "non-canary: $(cat "$tmp/v.txt")"; fi

r=$(step role)
echo '{"error": "sysbench did not start"}' > "$r/summary.json"
validate "$r" --require-files summary.json --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'summary.json reports an error' "$tmp/v.txt"; then pass "a files= result JSON with an error is invalid, not just present"; else fail "summary error: $(cat "$tmp/v.txt")"; fi
echo '{"sysbench": {"tps": 300}}' > "$r/summary.json"
validate "$r" --require-files summary.json --require-metrics 0 --rate 300 --min-tps-pct 50
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a role step with a clean summary stays valid"; else fail "clean role step: $(cat "$tmp/v.txt")"; fi

c=$(step compact)
printf '1000,10,5\n1001,10,5\n1002,10,5\n1003,10,5\n1004,20,0\n1005,,\n' > "$c/samples.csv"
validate "$c" --require-metrics 0
if [ "$?" -eq 0 ] && python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1]))["pauses"]; assert len(p) == 1 and p[0]["stall_count"] == 1 and p[0]["samples"] == 6, p' "$tmp/v.json"; then
  pass "the headerless compact sampler file is read and its stall is found"
else
  fail "compact samples: $(cat "$tmp/v.json")"
fi
python3 -I - "$c/samples.csv" <<'PY'
import sys
start, rows, applied = 1765000000000, [], 10
for i in range(60):
    if i < 10 or i >= 26:
        applied += 50
    rows.append("%d,%d,%d" % (start + i * 200, applied, 0 if i == 59 else 500))
open(sys.argv[1], "w").write("\n".join(rows) + "\n")
PY
validate "$c" --require-metrics 0
if [ "$?" -eq 0 ] && python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1]))["pauses"][0]; assert p["max_sample_gap_s"] < 0.3 and p["stall_count"] == 1 and abs(p["stall_max_s"] - 3.2) < 0.01, p' "$tmp/v.json"; then
  pass "a millisecond sampler epoch is read in seconds: a 200 ms period is no gap and a 3.2 s stall is found"
else
  fail "millisecond compact samples: $(cat "$tmp/v.txt") $(cat "$tmp/v.json")"
fi
: > "$c/samples.csv"
validate "$c" --require-metrics 0
if [ "$?" -eq 10 ] && grep -q 'no readable samples.csv' "$tmp/v.txt"; then pass "an empty compact sampler file is missing evidence"; else fail "empty compact samples: $(cat "$tmp/v.txt")"; fi

h=$(step harness)
mkdir -p "$h/run-1"
echo '{"status": "ok", "bench_harness": "bench/run_cdc_apply.sh", "scenario": "live"}' > "$h/run-1/meta.json"
validate "$h" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ] && grep -q 'no readable samples.csv in harness/run-1' "$tmp/v.txt"; then pass "a run_cdc_apply run without sampler data cannot be valid"; else fail "harness run without samples: $(cat "$tmp/v.txt")"; fi
echo '{"status": "ok", "scenario": "drain"}' > "$h/run-1/meta.json"
validate "$h" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ]; then pass "an older CDC run without the harness name but with a sampled scenario needs sampler data too"; else fail "old drain run without samples: $(cat "$tmp/v.txt")"; fi
echo '{"status": "ok", "bench_harness": "bench/run_proxysql.sh", "scenario": "b"}' > "$h/run-1/meta.json"
validate "$h" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a ProxySQL run, which starts no sampler, is not asked for sampler data"; else fail "proxysql run: $(cat "$tmp/v.txt")"; fi
echo '{"status": "ok", "bench_harness": "bench/run_cdc_apply.sh", "scenario": "live"}' > "$h/run-1/meta.json"
printf 'epoch,Duckdb_cdc_applied,Duckdb_cdc_backlog_records\n1000,10,5\n1001,20,5\n' > "$h/run-1/samples.csv"
validate "$h" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "the same harness run with sampler data is valid"; else fail "harness run with samples: $(cat "$tmp/v.txt")"; fi
rm "$h/run-1/samples.csv"
echo '{"status": "partial", "ceiling_hit": "1", "bench_harness": "bench/run_cdc_apply.sh"}' > "$h/run-1/meta.json"
validate "$h" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = ceiling ] && grep -q 'no readable samples.csv' "$tmp/v.txt"; then pass "a ceiling verdict keeps the missing sampler data as a note"; else fail "ceiling without samples: $(cat "$tmp/v.txt")"; fi

meta() {
  python3 -I -c 'import json, sys; json.dump(dict(a.split("=", 1) for a in sys.argv[2:]), open(sys.argv[1], "w", encoding="utf-8"))' "$@"
}
ceil="rate 8000 tx/s is above what the source delivers: sysbench stopped with 'The event queue is full' (ceiling), see /srv/bench/x/run-1/sysbench-b.txt"
x=$(step mixed)
mkdir -p "$x/run-1"
meta "$x/run-1/meta.json" status=partial ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=$ceil"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = ceiling ]; then pass "a run that is partial only because of the ceiling keeps the ceiling verdict"; else fail "ceiling with its own reason: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=partial ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=$ceil; $ceil"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = ceiling ]; then pass "a ceiling reached in two scenarios of one run is still only the ceiling"; else fail "two ceiling reasons: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=partial ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=$ceil; scenario B: the ProxySQL query rules were not restored (see proxy_rules_restored in meta)"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ] && [ "$(verdict)" = invalid ] && grep -q 'query rules were not restored' "$tmp/v.txt"; then pass "a failure next to the ceiling (rules not restored) makes the run invalid instead of hiding behind the ceiling"; else fail "ceiling plus another failure: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=partial ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=scenario D: 3 SELECT digest(s) outside hostgroup 30; $ceil"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ] && grep -q 'outside hostgroup 30' "$tmp/v.txt"; then pass "a failure recorded before the ceiling is found as well"; else fail "failure before the ceiling: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=failed ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=$ceil"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ] && grep -q 'harness status of mixed/run-1 is failed' "$tmp/v.txt"; then pass "a run that failed after hitting the ceiling is invalid"; else fail "failed run with ceiling_hit: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=partial steady_flat=0 bench_harness=bench/run_proxysql.sh "partial_reasons=the backlog grew during the steady window"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 0 ] && [ "$(verdict)" = not_flat ]; then pass "a steady run that is partial only because the backlog grew keeps the not_flat verdict"; else fail "not_flat with its own reason: $(cat "$tmp/v.txt")"; fi
meta "$x/run-1/meta.json" status=partial steady_flat=0 bench_harness=bench/run_proxysql.sh "partial_reasons=the backlog grew during the steady window; summarize.py failed for this run"
validate "$x" --require-metrics 0 --require-runs 1
if [ "$?" -eq 10 ] && grep -q 'summarize.py failed' "$tmp/v.txt"; then pass "a failure next to the backlog growth makes the steady run invalid"; else fail "not_flat plus another failure: $(cat "$tmp/v.txt")"; fi

d=$(step coverage)
drain_run "$d/run_1.json"
printf 'metric,unit,node,samples,p50,p95,p99,max\ncpu_busy_pct,%%,cli,600,10,20,30,40\ncpu_busy_pct,%%,rep,600,30,60,70,80\ncpu_steal_pct,%%,src,600,0.1,0.2,0.3,0.4\n' > "$tmp/cov.csv"
validate "$d" --require-files 'run_*.json' --metrics-csv "$tmp/cov.csv" --roles src=source,rep=replica,cli=client --window-sec 600
if [ "$?" -eq 10 ] && grep -q 'no metrics for source (src)' "$tmp/v.txt"; then pass "a node that has no CPU samples at all in the report invalidates the run"; else fail "node without samples: $(cat "$tmp/v.txt")"; fi
validate "$d" --require-files 'run_*.json' --metrics-csv "$tmp/cov.csv" --roles src=source,rep=replica,cli=client
if [ "$?" -eq 10 ] && grep -q 'no metrics for source (src)' "$tmp/v.txt"; then pass "the missing node is found without a window length too"; else fail "node without samples, no window: $(cat "$tmp/v.txt")"; fi
validate "$d" --require-files 'run_*.json' --metrics-csv "$tmp/cov.csv" --roles src=source,rep=replica,cli=client --window-sec 600 --require-metrics 0
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "a step that does not require metrics is not asked for every node"; else fail "coverage with metrics=0: $(cat "$tmp/v.txt")"; fi
printf 'cpu_busy_pct,%%,src,600,20,30,40,50\n' >> "$tmp/cov.csv"
validate "$d" --require-files 'run_*.json' --metrics-csv "$tmp/cov.csv" --roles src=source,rep=replica,cli=client --window-sec 600
if [ "$?" -eq 0 ] && [ "$(verdict)" = valid ]; then pass "with a CPU row for every role the run is valid"; else fail "full coverage: $(cat "$tmp/v.txt")"; fi

if [ "$FAILED" -eq 0 ]; then echo "== OK: validate_run checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
