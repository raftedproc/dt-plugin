#!/usr/bin/env bash
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
AWS=$(cd "$HERE/.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
tmp=$(mktemp -d)
cleanup() {
  local f
  for f in "$tmp"/pids-*; do [ -f "$f" ] && xargs kill < "$f" 2> /dev/null; done
  rm -rf "$tmp"
}
trap cleanup EXIT

check() {
  local name=$1
  if python3 -I - "$AWS" "$tmp" > "$tmp/out.txt" 2>&1; then pass "$name"; else fail "$name: $(cat "$tmp/out.txt")"; fi
}

PRELUDE='import importlib.util, json, os, sys
def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(sys.argv[1], name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
node = load("ceiling_node")
summary = load("ceiling_summary")
tmp = sys.argv[2]
def status(applied, received=0, pending=0, **extra):
    s = {"Duckdb_cdc_applied": str(applied), "Duckdb_cdc_received": str(received), "Duckdb_cdc_pending_records": str(pending)}
    s.update({"Duckdb_cdc_" + k: str(v) for k, v in extra.items()})
    return s
def sample(t, applied, received=0, pending=0, threads=None, **extra):
    return {"t": t, "status": status(applied, received, pending, **extra), "threads": threads or {}}
'

check "short_symbol drops parameter lists outside templates and names the anonymous namespace" <<PY
$PRELUDE
assert node.short_symbol("ns::f(int, std::vector<int>)") == "ns::f"
assert node.short_symbol("ns::g<std::pair<int, (anonymous namespace)::X>>(int)") == "ns::g<std::pair<int, {anon}::X>>"
assert node.short_symbol("(anonymous namespace)::h()") == "{anon}::h"
PY

check "fold turns perf script output into root-first stacks per thread" <<PY
$PRELUDE
text = """mariadbd 101 
\t    7f00 leaf(int)+0x10 (/usr/lib/libx.so)
\t    7f01 mid (/usr/sbin/mariadbd)
\t    7f02 [unknown] (/usr/lib/libc.so.6)

mariadbd 101 
\t    7f00 leaf(int)+0x10 (/usr/lib/libx.so)
\t    7f01 mid (/usr/sbin/mariadbd)
\t    7f02 [unknown] (/usr/lib/libc.so.6)

cdc 202 
\t    7f05 other;name (/usr/sbin/mariadbd)
"""
counts = node.fold(text.splitlines())
assert counts == {"tid-101;[libc.so.6];mid;leaf": 2, "tid-202;other:name": 1}, counts
PY

check "window fractions must lie in [0, 1)" <<PY
$PRELUDE
import argparse
assert node.fractions("0.1, 0.35") == [0.1, 0.35]
try:
    node.fractions("0.1 1.0")
    raise SystemExit("1.0 accepted")
except argparse.ArgumentTypeError:
    pass
PY

check "an eu-stack exit 1 with thread stacks is usable, without them or from gdb it is not" <<PY
$PRELUDE
both = "PID 1 - process\nTID 1:\n#0  0x1 f\nTID 2:\n#0  0x2 g\n"
assert node.stack_usable("eu-stack", 0, "") and node.stack_usable("eu-stack", 1, both)
assert not node.stack_usable("eu-stack", 1, "eu-stack: dwfl_thread_getframes: no matching address range\n")
assert not node.stack_usable("gdb", 1, both) and not node.stack_usable("eu-stack", "timeout", both)
PY

check "table_summary copes with tables missing on one side and with empty tables" <<PY
$PRELUDE
assert summary.table_summary({})["dead_pct"] is None
r = summary.table_summary({"stored": {"sbtest1": 0, "sbtest2": 0}, "live": {"sbtest1": 0, "sbtest2": 0}})
assert r["dead_pct"] is None and r["worst_table_dead_pct"] == 0.0, r
r = summary.table_summary({"stored": {"sbtest1": 120, "sbtest2": 100}, "live": {"sbtest1": 100, "sbtest2": 100}})
assert r["dead_pct"] == 9.1 and r["worst_table_dead_pct"] == 16.7, r
PY

check "the rate outside stack snapshots skips every sample interval a snapshot overlaps" <<PY
$PRELUDE
samples = [sample(0, 0), sample(1, 100), sample(2, 110), sample(3, 210)]
assert summary.outside_stacks(samples, []) == 70
assert summary.outside_stacks(samples, [{"start": 1.2, "end": 1.8}]) == 100
PY

check "the source phase ends at the last sample where received grew and reports the reader rate" <<PY
$PRELUDE
samples = [sample(0, 0, 0), sample(2, 100, 180), sample(4, 200, 360), sample(6, 300, 360), sample(8, 360, 360)]
p = summary.source_phase(samples, 100, 8)
assert p["seconds"] == 4 and p["tps"] == 50 and p["reader_tps"] == 90 and p["pending_at_end"] == 0, p
assert summary.source_phase(samples[:1] + [sample(1, 10, 0)], 100, 8) is None
PY

check "interval lists threads that start inside it apart from the per-thread shares" <<PY
$PRELUDE
a = sample(0, 0, threads={"1": ["main", 100]})
b = sample(2, 100, threads={"1": ["main", 200], "2": ["late", 50]})
r = summary.interval(a, b, 100, 8)
assert [t["tid"] for t in r["threads_top"]] == ["1"] and r["threads_top"][0]["core_share"] == 0.5, r["threads_top"]
assert r["threads_started_inside"] == [{"tid": "2", "comm": "late", "core_share_at_least": 0.25}], r["threads_started_inside"]
PY

check "parse_stacks reads eu-stack and gdb output" <<PY
$PRELUDE
p = os.path.join(tmp, "s.txt")
open(p, "w").write("TID 7:\n#0  0x00007f clock_nanosleep\n#1  0x00007e myduck::cdc::Loop(int) - /usr/lib/x.so\nThread 2 (Thread 0x7f (LWP 9)):\n#0  0x1 in poll () from /lib/libc.so.6\n#1  0x2 in (anonymous namespace)::Run (a=1) at x.cc:3\n")
t = summary.parse_stacks(p)
assert t == {"7": ["clock_nanosleep", "myduck::cdc::Loop"], "9": ["poll", "{anon}::Run"]}, t
PY

check "episodes match runs by start time, also when the release was seen late, and live windows say whether the reader still read the source" <<PY
$PRELUDE
step = os.path.join(tmp, "cprof-x")
ep = os.path.join(step, "ceiling", "node", "ep-001")
os.makedirs(ep)
rows = [sample(100 + i, i * 1000, min(i * 1500, 9000), max(min(i * 1500, 9000) - i * 1000, 0)) for i in range(0, 11)]
with open(os.path.join(ep, "samples.jsonl"), "w") as f:
    for r in rows:
        f.write(json.dumps(r) + "\n")
json.dump({"index": 1, "pid": "1", "release_t": 100, "armed_t": 100, "applied0": 0, "pending0": 9000, "live_records": 9000,
           "tables_before": {"stored": {"sbtest1": 110}, "live": {"sbtest1": 100}}, "windows": [
               {"name": "w1", "fraction": 0.1, "start": 101, "end": 103, "file": None, "stored_rows": {"sbtest1": 105}},
               {"name": "w2", "fraction": 0.8, "start": 107, "end": 109, "file": None, "stored_rows": {"sbtest1": 110}}],
           "stacks": [], "clk_tck": 100, "ncpu": 8, "end_reason": "drained"}, open(os.path.join(ep, "episode.json"), "w"))
json.dump({"name": "x_rbase_1", "variant": "base", "round": 1, "start_ts": 101.5, "records": 9000, "secs": 9, "records_per_s": 1000},
          open(os.path.join(step, "run_base_1.json"), "w"))
results, unmatched, extra = summary.step(step)
assert not unmatched and not extra and len(results) == 1, (unmatched, extra)
r = results[0]
assert [w["reader_growing"] for w in r["windows"]] == [True, False], r["windows"]
assert r["source_phase"]["seconds"] == 6 and r["tables_before"]["dead_pct"] == 9.1, r
text = summary.breakdown("cprof-x/base", results)
assert "while the reader still read the source" in text and "1.0k tx/s" in text, text
assert "used: round 1: w1 at 0.10 of the backlog, 4.8% deleted rows" in text, text
tail = [dict(results[0], windows=[dict(w, reader_growing=False) for w in results[0]["windows"]])]
text = summary.breakdown("cprof-x/base", tail)
assert "in the spool tail" in text and "round 1: w2 at 0.80 of the backlog, 9.1% deleted rows" in text, text
json.dump(dict(json.load(open(os.path.join(ep, "episode.json"))), live_records=0, release_t=104, armed_t=99, release_seen_late=True),
          open(os.path.join(ep, "episode.json"), "w"))
results, unmatched, extra = summary.step(step)
assert not unmatched and results[0]["match_gap_s"] == 0.0 and results[0]["anchor_t"] == 100, results[0]
PY

mkdir -p "$tmp/fin/ep-001" "$tmp/bin"
: > "$tmp/fin/ep-001/w1.perf.data"
cat > "$tmp/bin/perf" <<'STUB'
#!/usr/bin/env bash
sleep 300 &
echo $! >> "$STUB_PIDS"
echo $$ >> "$STUB_PIDS"
wait
STUB
chmod +x "$tmp/bin/perf"
alive() { local p n=0; while read -r p; do kill -0 "$p" 2> /dev/null && n=$((n + 1)); done < "$1"; echo "$n"; }
: > "$tmp/pids-timeout"
STUB_PIDS="$tmp/pids-timeout" timeout 60 python3 -I "$AWS/ceiling_node.py" finalize --out "$tmp/fin" --perf-bin "$tmp/bin/perf" --file-timeout 1 --jobs 1 > /dev/null 2>&1
rc=$?
if [ "$rc" -eq 1 ] && [ "$(wc -l < "$tmp/pids-timeout")" -eq 4 ] && [ "$(alive "$tmp/pids-timeout")" -eq 0 ]; then
  pass "a per-file timeout kills perf report and perf script with their children"
else
  fail "per-file timeout: rc $rc, $(alive "$tmp/pids-timeout") of $(wc -l < "$tmp/pids-timeout") processes alive"
fi
: > "$tmp/pids-term"
STUB_PIDS="$tmp/pids-term" python3 -I "$AWS/ceiling_node.py" finalize --out "$tmp/fin" --perf-bin "$tmp/bin/perf" --file-timeout 120 --jobs 1 > /dev/null 2>&1 &
fin=$!
for _ in $(seq 1 50); do [ "$(wc -l < "$tmp/pids-term")" -ge 2 ] && break; sleep 0.1; done
kill -TERM "$fin"
wait "$fin"
rc=$?
if [ "$rc" -eq 143 ] && [ "$(wc -l < "$tmp/pids-term")" -ge 2 ] && [ "$(alive "$tmp/pids-term")" -eq 0 ]; then
  pass "SIGTERM to finalize kills the running perf process groups"
else
  fail "SIGTERM to finalize: rc $rc, $(alive "$tmp/pids-term") of $(wc -l < "$tmp/pids-term") processes alive"
fi

if [ "$FAILED" -eq 0 ]; then echo "== OK: ceiling profiler checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
