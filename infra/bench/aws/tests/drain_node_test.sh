#!/usr/bin/env bash
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
SCRIPT=${DRAIN_SCRIPT:-$ROOT/ansible/roles/bench/files/drain_node.py}
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/cnf"

cat > "$tmp/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/systemctl.log"
if [ "$1" = start ] && [ -n "${STUB_SLOW_START:-}" ]; then
  : > "$STUB_DIR/starting"
  sleep 120 &
  wait
fi
if [ "$1" = start ] && [ -f "$STUB_DIR/start-fails" ]; then
  echo "start failed" >&2
  exit 1
fi
exit 0
STUB

printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sync"

REAL_CP=$(command -v cp)
cat > "$tmp/bin/cp" <<STUB
#!/usr/bin/env bash
if [ -n "\${STUB_SLOW_CP:-}" ]; then
  echo \$\$ > "\$STUB_DIR/cp.pid"
  sleep 120 &
  echo \$! > "\$STUB_DIR/cp-child.pid"
  wait
  exit 1
fi
exec "$REAL_CP" "\$@"
STUB

cat > "$tmp/bin/pidof" <<'STUB'
#!/usr/bin/env bash
echo "$STUB_PID"
STUB

cat > "$tmp/bin/mariadb" <<'STUB'
#!/usr/bin/env python3
import os, sys
d = os.environ["STUB_DIR"]
sql = sys.argv[-1]
def rd(name, default):
    p = os.path.join(d, name)
    return open(p).read().strip() if os.path.exists(p) else default
def wr(name, value):
    open(os.path.join(d, name), "w").write(str(value))
if sql.startswith("SELECT 1"):
    sys.exit(0)
if sql.startswith("SET GLOBAL duckdb_cdc_enabled=ON"):
    wr("enabled", 1)
    wr("calls", 0)
    sys.exit(0)
def stage(event):
    proc, stages = os.environ.get("STUB_PROC"), os.environ.get("STUB_STAGES")
    if not proc or not stages:
        return
    import json, shutil
    tasks = json.load(open(stages)).get(event)
    if tasks is None:
        return
    base = os.path.join(proc, os.environ["STUB_PID"], "task")
    shutil.rmtree(base, ignore_errors=True)
    for tid, (comm, user, system) in tasks.items():
        os.makedirs(os.path.join(base, tid))
        open(os.path.join(base, tid, "comm"), "w").write(comm + "\n")
        open(os.path.join(base, tid, "stat"), "w").write(f"{tid} ({comm}) S 1 1 1 0 -1 0 0 0 0 0 {user} {system} 0 0 20 0 1 0 1 0 0\n")
if sql.startswith("SET GLOBAL duckdb_cdc_apply_hold=OFF"):
    wr("hold_off", 1)
    open(os.path.join(d, "status.log"), "a").write("hold_off\n")
    stage("hold_off")
    sys.exit(0)
if sql.startswith("SELECT id FROM information_schema.processlist"):
    print("42")
    sys.exit(0)
if sql.startswith("KILL QUERY"):
    open(os.path.join(d, "killed.log"), "a").write(sql + "\n")
    sys.exit(0)
if sql.startswith("SELECT duckdb_checkpoint(1)"):
    stage("checkpoint")
    wr("checkpoint_applied", rd("applied", "none"))
    wr("checkpoint_done", 1)
    if os.environ.get("STUB_CHECKPOINT_FAILS"):
        print("ERROR 1105 (HY000): Cannot CHECKPOINT: there are other write transactions active", file=sys.stderr)
        sys.exit(1)
    import time
    time.sleep(float(os.environ.get("STUB_CHECKPOINT_S", "0")))
    wal = os.environ.get("STUB_WAL")
    if wal and os.path.exists(wal):
        open(wal, "w").close()
    print("size_before=4096 size_after=8192")
    sys.exit(0)
if sql.startswith("SHOW GLOBAL VARIABLES"):
    print("duckdb_cdc_exp_key_arena\t" + os.environ.get("STUB_KEY_ARENA", "ON"))
    print("duckdb_cdc_inject_workers\t" + os.environ.get("STUB_WORKERS", "4"))
    if os.environ.get("STUB_SPOOL"):
        print("duckdb_cdc_spool_bytes\t" + os.environ["STUB_SPOOL"])
    sys.exit(0)
if sql.startswith("SHOW GLOBAL STATUS"):
    full = "LIKE 'Duckdb_cdc_%'" in sql
    open(os.path.join(d, "status.log"), "a").write(("full" if full else sql) + "\n")
    lines = []
    real_print = print
    def print(line):
        if full or "'" + line.split("\t")[0] + "'" in sql:
            lines.append(line)
    received = int(os.environ["STUB_RECEIVED"])
    applied = int(rd("applied", os.environ["STUB_APPLIED"]))
    if rd("enabled", "0") == "0":
        state, rec, app = "STOPPED", 0, 0
    else:
        calls = int(rd("calls", 0))
        wr("calls", calls + 1)
        if calls < int(os.environ.get("STUB_RECOVERING_CALLS", "0")):
            state, rec, app = "RECOVERING", 0, 0
        else:
            state, rec, app = "RUNNING", received, applied
            if os.environ.get("STUB_LIVE"):
                rec = min(received, int(os.environ["STUB_APPLIED"]) + 1500 * calls)
                applied = min(rec, applied + 1000)
                wr("applied", applied)
                app = applied
            elif rd("hold_off", "0") == "1":
                applied = min(received, applied + 1000)
                wr("applied", applied)
                app = applied
    done = rd("checkpoint_done", "0") == "1"
    if rd("hold_off", "0") == "1" and os.environ.get("STUB_DRAIN_ERROR"):
        state = "ERROR"
    if done and os.environ.get("STUB_STATE_AFTER"):
        state = os.environ["STUB_STATE_AFTER"]
    print("Duckdb_cdc_state\t" + state)
    print("Duckdb_cdc_commit_failures\t" + (os.environ.get("STUB_COMMIT_FAILURES", "0") if done else "0"))
    print("Duckdb_cdc_background_checkpoints\t" + str(5 + (int(os.environ.get("STUB_CHECKPOINT_BG", "0")) if done else 0)))
    print("Duckdb_cdc_compactions\t2")
    print("Duckdb_cdc_compaction_phase\t" + (os.environ.get("STUB_PHASE_AFTER", "0") if done else "0"))
    print("Duckdb_cdc_received\t" + str(rec))
    print("Duckdb_cdc_applied\t" + str(app))
    print("Duckdb_cdc_key_arena_runs\t" + str(app // 100))
    print("Duckdb_cdc_error\tstub error")
    real_print("\n".join(lines))
    sys.exit(0)
sys.exit(0)
STUB
chmod +x "$tmp/bin/"*

new_datadir() {
  rm -rf "$tmp/mysql" "$tmp/snap" "$tmp/mysql".cdc-drain-* "$tmp/state"
  mkdir -p "$tmp/mysql" "$tmp/snap/mysql" "$tmp/state"
  echo old > "$tmp/mysql/marker"
  echo snap > "$tmp/snap/mysql/marker"
  chmod 600 "$tmp/snap/mysql/marker"
  ln -s marker "$tmp/snap/mysql/link"
}

run_drain() {
  PATH="$tmp/bin:$PATH" STUB_DIR="$tmp/state" STUB_PID=$$ "$@" python3 -I "$SCRIPT" --name t --target-records 3000 \
    --snapshot "$tmp/snap" --datadir "$tmp/mysql" --config-dir "$tmp/cnf" --timeout "${DRAIN_TIMEOUT:-120}" --checkpoint-timeout "${DRAIN_CHECKPOINT_TIMEOUT:-60}" --extra-cnf "${DRAIN_CNF:-}" --poll 0.01 ${DRAIN_PROC:+--proc-root "$DRAIN_PROC"} ${DRAIN_ROUND:+--round "$DRAIN_ROUND" --position 2 --variant knob} ${DRAIN_SOURCE:+--from-source "$DRAIN_SOURCE"} ${DRAIN_FINAL:+--final-checkpoint "$DRAIN_FINAL"}
}

python3 -I - "$SCRIPT" <<'CHECK' && pass "end and half times are interpolated from the hold point, also when the first poll crosses the target" || fail "interpolation of the end and half times"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("drain_node", sys.argv[1])
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
first_poll = [(0.0, 0), (0.05, 1000)]
assert abs(d.end_time(first_poll, 1000) - 0.05) < 1e-9
half, first, second = d.half_rates(first_poll, 0, 1000, 0.05)
assert abs(half - 0.025) < 1e-9 and first == second == 20000, (half, first, second)
steps = [(0.0, 0), (0.05, 600), (0.10, 600), (0.15, 1200)]
assert abs(d.end_time(steps, 1000) - (0.10 + 0.05 * 400 / 600)) < 1e-9
half, first, second = d.half_rates(steps, 0, 1000, d.end_time(steps, 1000))
assert abs(half - 0.05 * 500 / 600) < 1e-9, half
assert abs(d.longest_no_progress(steps) - 0.05) < 1e-9
assert d.end_time([(0.0, 1000)], 1000) == 0.0
CHECK

python3 -I - "$SCRIPT" <<'CHECK' && pass "settings compare sizes with K, M, G, T suffixes in base 1024 and booleans in any spelling, names with dashes or underscores" || fail "setting normalisation"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("drain_node", sys.argv[1])
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
assert d.same_value("24G", "25769803776") and d.same_value("24g", "25769803776")
assert d.same_value("512k", "524288") and d.same_value("64M", "67108864") and d.same_value("1T", "1099511627776")
assert not d.same_value("24G", "25769803777") and not d.same_value("1G", "1G1")
assert d.same_value("true", "ON") and d.same_value("1", "on") and d.same_value("OFF", "0") and d.same_value("false", "OFF")
assert not d.same_value("ON", "OFF") and not d.same_value("1", "4") and not d.same_value("ON", None)
r = d.requested_settings("duckdb_cdc_spool_bytes=24G; duckdb-cdc-exp-key-arena=true;innodb_buffer_pool_size=1G;duckdb-max-threads = 8")
assert r == {"duckdb_cdc_spool_bytes": "24G", "duckdb_cdc_exp_key_arena": "TRUE", "duckdb_max_threads": "8"}, r
CHECK

new_datadir
out=$(STUB_RECEIVED=1000000 STUB_APPLIED=997000 STUB_RECOVERING_CALLS=3 run_drain env)
rc=$?
if [ "$rc" -eq 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert r['records']==3000, r; assert 'error' not in r" "$out"; then
  pass "the baseline is taken after the reader left RECOVERING: the drain counts exactly the backlog"
else
  fail "wrong record count with a baseline read during RECOVERING (rc $rc): $out"
fi
[ "$(stat -c %a "$tmp/mysql/marker")" = 600 ] && [ -L "$tmp/mysql/link" ] && pass "the installed datadir keeps modes and symlinks (cp -a)" || fail "the datadir copy lost modes or symlinks"
grep -q snap "$tmp/mysql/marker" && pass "the snapshot replaced the datadir" || fail "the datadir was not replaced"

new_datadir
out=$(STUB_RECEIVED=1000000 STUB_APPLIED=997000 STUB_RECOVERING_CALLS=0 run_drain env)
python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert r['records']==3000 and r['first_half_records_per_s']>0, r" "$out" && pass "the baseline right after the first status read gives the same count" || fail "wrong count without a RECOVERING phase: $out"

new_datadir
: > "$tmp/state/start-fails"
out=$(STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && grep -q old "$tmp/mysql/marker" && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert r['error'] and r['restored_datadir'] is True" "$out"; then
  pass "a failed start puts the previous datadir back and reports the error"
else
  fail "a failed start did not restore the datadir (rc $rc): $out"
fi

new_datadir
out=$(DRAIN_TIMEOUT=15 STUB_RECEIVED=1000000 STUB_APPLIED=999000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'unapplied' in r['error'], r" "$out"; then
  pass "a spool smaller than the expected backlog is an error, not a result"
else
  fail "a short spool was accepted (rc $rc): $out"
fi

new_datadir
out=$(DRAIN_CNF="duckdb-cdc-exp-key-arena=ON" STUB_KEY_ARENA=ON STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
python3 -I -c "
import json,sys
r=json.loads(sys.argv[1])
s=r['switches']['key_arena']
assert s['in_effect']=='ON' and s['runs']>0, r
assert r['counters']['Duckdb_cdc_applied']==3000 and r['secs_exact']>0, r
assert r['cpu_window_s'] >= r['secs_exact'] >= r['half_secs'] > 0 and r['cpu_s'] >= 0, r
assert r['samples'] == 3, r
assert r['requested'] == {'duckdb_cdc_exp_key_arena': 'ON'} and r['settings']['duckdb_cdc_exp_key_arena'] == 'ON', r
" "$out" && pass "a switch in effect is recorded with its run counter, the counter deltas and the CPU window" || fail "switch report: $out"
python3 -I - "$out" "$tmp/state/status.log" <<'CHECK' && pass "the drain loop polls three variables by exact name, the full status is read only at the window edges" || fail "drain polling: $out $(cat "$tmp/state/status.log")"
import json, sys
r = json.loads(sys.argv[1])
log = open(sys.argv[2]).read().splitlines()
after = log[log.index("hold_off") + 1:]
narrow = "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_received'; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_applied'"
assert r['samples'] >= 3 and after == [narrow] * r['samples'] + ["full", "full"], after
assert log[log.index("hold_off") - 1] == "full", log
CHECK

new_datadir
head -c 65536 /dev/zero > "$tmp/snap/mysql/__duckdb.db.wal"
out=$(STUB_CHECKPOINT_S=0.4 STUB_WAL="$tmp/mysql/__duckdb.db.wal" STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
python3 -I -c "
import json,sys
r=json.loads(sys.argv[1])
assert 'error' not in r, r
assert r['durable_secs'] - r['secs_exact'] >= 0.4 and r['checkpoint_secs'] >= 0.4, r
assert r['durable_secs'] >= r['cpu_window_s'] + r['checkpoint_secs'] - 0.002, r
assert r['durable_records_per_s'] < r['records_per_s'] and abs(r['durable_records_per_s'] * r['durable_secs'] / 3000 - 1) < 0.01, r
assert r['durable_cpu_s'] >= r['cpu_s'] >= 0 and r['durable_cpu_us_per_record'] >= r['cpu_us_per_record'], r
assert r['durable_write_bytes'] >= r['write_bytes'] >= 0, r
assert r['checkpoint'] == 'size_before=4096 size_after=8192', r
assert r['wal_bytes_before_checkpoint'] == 65536 and r['wal_bytes_after_checkpoint'] == 0, r
assert isinstance(r['checkpoint_counters'], dict), r
assert r['checkpoint_contended'] is False and r['checkpoint_contention']['Duckdb_cdc_background_checkpoints'] == 0, r
assert r['checkpoint_contention']['compaction_phase_before'] == 0 and r['checkpoint_contention']['compaction_phase_after'] == 0, r
" "$out" && pass "the durable window runs a synchronous checkpoint after the applied end and reports time, CPU, writes and the WAL before and after" || fail "durable window: $out"
python3 -I -c "
import json,sys
r=json.loads(sys.argv[1])
assert abs(r['end_ts'] - r['start_ts'] - r['secs_exact']) < 0.002, r
assert abs(r['durable_end_ts'] - r['start_ts'] - r['durable_secs']) < 0.002, r
a, d = r['windows']['applied'], r['windows']['durable']
assert a['start_ts'] <= r['start_ts'] + 0.01 and d['end_ts'] >= r['durable_end_ts'] - 0.01, r
assert abs(a['end_ts'] - (r['start_ts'] + r['cpu_window_s'])) < 0.05 and d['seconds'] >= a['seconds'] + 0.4, r
for w in (a, d):
    assert 0 <= w['cpu_steal_pct'] <= w['cpu_busy_pct'] + w['cpu_steal_pct'] <= 200 and 0 <= w['disk_util_pct'] <= 100, w
assert 0 < r['max_poll_gap_s'] < 5 and r['requested'] == {}, r
" "$out" && pass "the run carries wall-clock start and end times, the poll gap and replica steal, busy and disk util for both windows" || fail "measurement windows: $out"
mkdir -p "$tmp/v/step"
printf '%s\n' "$out" > "$tmp/v/step/run_1.json"
if python3 -I "$ROOT/bench/aws/validate_run.py" --label t --dir "$tmp/v/step" --require-files 'run_*.json' --require-metrics 0 --max-steal 100 --io-util 100 --out "$tmp/v/v.json" > /dev/null && grep -q '"verdict": "valid"' "$tmp/v/v.json"; then
  pass "validate_run accepts the run JSON that drain_node writes"
else
  fail "validate_run rejects the drain_node output: $(cat "$tmp/v/v.json")"
fi
[ "$(tail -n 1 "$tmp/state/systemctl.log")" = "start mariadb" ] && pass "the server is not stopped after the measurement: the checkpoint is the last thing the script does to it" || fail "systemctl after the measurement: $(tail -n 1 "$tmp/state/systemctl.log")"
[ "$(cat "$tmp/state/checkpoint_applied")" = 1000000 ] && pass "the checkpoint starts only after every record is applied" || fail "the checkpoint ran before the drain finished: $(cat "$tmp/state/checkpoint_applied")"

new_datadir
out=$(DRAIN_SOURCE=1 STUB_LIVE=1 STUB_RECEIVED=1030000 STUB_APPLIED=1000000 run_drain env)
rc=$?
if [ "$rc" -eq 0 ] && python3 -I - "$out" "$tmp/state/status.log" "$tmp/cnf/z95-drain.cnf" <<'CHECK'
import json, sys
r = json.loads(sys.argv[1])
assert "error" not in r and r["from_source"] is True, r
assert r["records"] <= 30000 and r["records"] >= 27000, r
assert r["reader_secs"] > 0 and r["reader_records_per_s"] > 0 and 0 < r["source_phase_share"] <= 1, r
assert "hold_off" not in open(sys.argv[2]).read().split(), "hold was switched"
assert "apply-hold" not in open(sys.argv[3]).read(), "the run cnf holds apply"
CHECK
then
  pass "--from-source 1 starts with apply running, waits for the reader to finish the source backlog and reports the reader and source-phase rates"
else
  fail "--from-source run (rc $rc): $out"
fi

new_datadir
out=$(DRAIN_FINAL=0 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
if python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'error' not in r and r['checkpoint']=={'skipped': True} and r['records']==3000, r" "$out" && [ ! -f "$tmp/state/checkpoint_done" ]; then
  pass "--final-checkpoint 0 ends the run without duckdb_checkpoint(1)"
else
  fail "--final-checkpoint 0: $out"
fi

new_datadir
mkdir -p "$tmp/proc"
python3 -I - "$tmp" <<'FAKE'
import json, os, sys
tmp = sys.argv[1]
first = {"101": ["mariadbd", 100, 20], "102": ["cdc_apply", 50, 10], "103": ["cdc_apply", 40, 0], "104": ["worker", 5, 5]}
stages = {
    "hold_off": {"101": ["mariadbd", 110, 22], "102": ["cdc_apply", 250, 10], "103": ["cdc_apply", 100, 0], "105": ["cdc_apply", 30, 0]},
    "checkpoint": {"101": ["mariadbd", 111, 22], "102": ["cdc_apply", 251, 10], "105": ["cdc_apply", 40, 0], "106": ["ck) pt", 20, 5]},
}
json.dump(stages, open(os.path.join(tmp, "stages.json"), "w"))
FAKE
PID=$$
python3 -I - "$tmp/proc" "$PID" <<'FIRST'
import os, sys
proc, pid = sys.argv[1], sys.argv[2]
first = {"101": ("mariadbd", 100, 20), "102": ("cdc_apply", 50, 10), "103": ("cdc_apply", 40, 0), "104": ("worker", 5, 5)}
for tid, (comm, user, system) in first.items():
    base = os.path.join(proc, pid, "task", tid)
    os.makedirs(base)
    open(os.path.join(base, "comm"), "w").write(comm + "\n")
    open(os.path.join(base, "stat"), "w").write(f"{tid} ({comm}) S 1 1 1 0 -1 0 0 0 0 0 {user} {system} 0 0 20 0 1 0 1 0 0\n")
FIRST
out=$(DRAIN_PROC="$tmp/proc" DRAIN_ROUND=3 STUB_PROC="$tmp/proc" STUB_STAGES="$tmp/stages.json" STUB_CHECKPOINT_S=0.2 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
CLK=$(python3 -I -c "import os; print(os.sysconf('SC_CLK_TCK'))")
python3 -I - "$out" "$CLK" <<'CHECK' && pass "per-thread CPU: deltas by thread name, appearing threads from zero, vanished threads to their last value, in both windows" || fail "per-thread CPU: $out"
import json, sys
r = json.loads(sys.argv[1])
clk = int(sys.argv[2])
assert 'error' not in r, r
assert r['round'] == 3 and r['position'] == 2 and r['variant'] == 'knob', r
a, d = r['threads'], r['threads_durable']
def by_name(report):
    return {row['name']: row for row in report['top']}
ga, gd = by_name(a), by_name(d)
assert a['clk_tck'] == clk
assert ga['cdc_apply']['cpu_s'] == round((200 + 60 + 30) / clk, 3) and ga['cdc_apply']['threads'] == 3, ga
assert ga['mariadbd']['cpu_s'] == round(12 / clk, 3), ga
assert 'worker' not in ga or ga['worker']['cpu_s'] == 0, ga
assert a['appeared'] == 1 and a['vanished'] == 1, a
assert [row['name'] for row in a['top']][0] == 'cdc_apply', a
assert abs(ga['cdc_apply']['share'] * a['window_s'] / ga['cdc_apply']['cpu_s'] - 1) < 0.02, a
assert gd['cdc_apply']['cpu_s'] == round((201 + 60 + 40) / clk, 3) and gd['cdc_apply']['threads'] == 3, gd
assert gd['mariadbd']['cpu_s'] == round(13 / clk, 3), gd
assert gd['ck) pt']['cpu_s'] == round(25 / clk, 3), gd
assert d['window_s'] >= a['window_s'] + 0.2 and d['appeared'] == 2 and d['vanished'] == 2, d
assert abs(a['total_cpu_s'] - sum(row['cpu_s'] for row in a['top']) - a['other_cpu_s']) < 0.002, a
assert a['process_cpu_s'] == r['cpu_s'] and d['process_cpu_s'] == r['durable_cpu_s'], (a, d, r)
for w in (a, d):
    assert abs(w['unattributed_cpu_s'] - (w['process_cpu_s'] - w['total_cpu_s'])) < 0.002, w
CHECK

new_datadir
out=$(STUB_CHECKPOINT_FAILS=1 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'Cannot CHECKPOINT' in r['error'] and 'durable_secs' not in r, r" "$out"; then
  pass "a failed checkpoint fails the run instead of reporting a durable time without the write"
  [ "$(tail -n 1 "$tmp/state/systemctl.log")" = "start mariadb" ] && pass "a failed checkpoint leaves the server running, no stop follows the failure" || fail "systemctl after the failed checkpoint: $(tail -n 1 "$tmp/state/systemctl.log")"
else
  fail "a failed checkpoint was accepted (rc $rc): $out"
fi

new_datadir
out=$(STUB_CHECKPOINT_BG=1 STUB_PHASE_AFTER=2 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
python3 -I -c "
import json,sys
r=json.loads(sys.argv[1])
assert 'error' not in r and r['checkpoint_contended'] is True, r
c=r['checkpoint_contention']
assert c['Duckdb_cdc_background_checkpoints'] == 1 and c['Duckdb_cdc_compactions'] == 0 and c['compaction_phase_after'] == 2, c
" "$out" && pass "a background checkpoint finished and a compaction running during the checkpoint mark it as contended, with the deltas" || fail "checkpoint contention: $out"

new_datadir
out=$(STUB_DRAIN_ERROR=1 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert r['error'] == 'stub error', r" "$out"; then
  pass "an ERROR state seen by the narrow poll fails the run with the error text from the full status"
else
  fail "ERROR during the drain (rc $rc): $out"
fi

new_datadir
out=$(STUB_COMMIT_FAILURES=2 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert '2 CDC commit failure' in r['error'] and 'durable_secs' not in r, r" "$out"; then
  pass "commit failures during the drain fail the run"
else
  fail "commit failures were accepted (rc $rc): $out"
fi

new_datadir
out=$(STUB_STATE_AFTER=ERROR STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'ERROR after the checkpoint' in r['error'], r" "$out"; then
  pass "a CDC ERROR state after the checkpoint fails the run"
else
  fail "an ERROR state after the checkpoint was accepted (rc $rc): $out"
fi

new_datadir
start=$(date +%s)
out=$(DRAIN_CHECKPOINT_TIMEOUT=1 STUB_CHECKPOINT_S=30 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
took=$(( $(date +%s) - start ))
if [ "$rc" -ne 0 ] && [ "$took" -lt 28 ] && grep -qx 'KILL QUERY 42' "$tmp/state/killed.log" && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'did not finish in 1s' in r['error'] and 'connection 42' in r['error'], r" "$out"; then
  pass "the checkpoint has its own timeout and the hanging checkpoint query is killed on the server"
else
  fail "checkpoint timeout (rc $rc, ${took}s): $out"
fi

new_datadir
out=$(DRAIN_CNF="duckdb-cdc-exp-key-arena=ON" STUB_KEY_ARENA=OFF STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'not in effect' in r['error'], r" "$out"; then
  pass "a requested switch that the server reports OFF fails the run"
else
  fail "a switch not in effect was accepted (rc $rc): $out"
fi

new_datadir
out=$(DRAIN_CNF="duckdb-cdc-inject-workers=1" STUB_WORKERS=4 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
rc=$?
if [ "$rc" -ne 0 ] && python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'duckdb_cdc_inject_workers=4' in r['error'], r" "$out"; then
  pass "a non-switch knob that the server ignored fails the run"
else
  fail "an ignored knob was accepted (rc $rc): $out"
fi

new_datadir
out=$(DRAIN_CNF="duckdb_cdc_spool_bytes=24G;duckdb-cdc-exp-key-arena=true" STUB_SPOOL=25769803776 STUB_KEY_ARENA=ON STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'error' not in r and r['requested'] == {'duckdb_cdc_spool_bytes': '24G', 'duckdb_cdc_exp_key_arena': 'TRUE'} and r['switches']['key_arena']['in_effect'] == 'ON', r" "$out" && pass "a size with a suffix and a boolean spelled true, given with underscores, are in effect" || fail "normalised settings: $out"
rm -rf "$tmp/v2" && mkdir -p "$tmp/v2/step" && printf '%s\n' "$out" > "$tmp/v2/step/run_1.json"
if python3 -I "$ROOT/bench/aws/validate_run.py" --label t --dir "$tmp/v2/step" --require-files 'run_*.json' --require-metrics 0 --max-steal 100 --io-util 100 --out "$tmp/v2/v.json" > /dev/null && grep -q '"verdict": "valid"' "$tmp/v2/v.json"; then
  pass "validate_run agrees with drain_node on the normalised settings"
else
  fail "validate_run rejects normalised settings: $(cat "$tmp/v2/v.json")"
fi

new_datadir
out=$(DRAIN_CNF="duckdb-cdc-inject-workers=1" STUB_WORKERS=1 STUB_RECEIVED=1000000 STUB_APPLIED=997000 run_drain env)
python3 -I -c "import json,sys; r=json.loads(sys.argv[1]); assert 'error' not in r and r['switches']=={}, r" "$out" && pass "a knob in effect passes and is not reported as a switch" || fail "knob in effect: $out"

wait_file() {
  local i
  for i in $(seq 200); do
    [ -e "$1" ] && return 0
    sleep 0.05
  done
  return 1
}

drain_in_background() {
  (
    cd "$tmp" || exit 1
    exec env PATH="$tmp/bin:$PATH" STUB_DIR="$tmp/state" STUB_PID=$$ "$@" python3 -I "$SCRIPT" --name t --target-records 3000 \
      --snapshot "$tmp/snap" --datadir "$tmp/mysql" --config-dir "$tmp/cnf" --timeout 120 --poll 0.01 > "$tmp/term.json"
  ) &
  DRAIN_PID=$!
}

new_datadir
drain_in_background STUB_SLOW_CP=1 STUB_RECEIVED=1000000 STUB_APPLIED=997000
if wait_file "$tmp/state/cp-child.pid"; then
  kill -TERM "$DRAIN_PID"
  wait "$DRAIN_PID"
  rc=$?
  cp_alive=0
  for f in cp.pid cp-child.pid; do kill -0 "$(cat "$tmp/state/$f")" 2> /dev/null && cp_alive=1; done
  if [ "$rc" -ne 0 ] && [ "$cp_alive" -eq 0 ] && grep -q old "$tmp/mysql/marker" && [ ! -e "$tmp/mysql.cdc-drain-new" ] \
     && python3 -I -c "import json,sys; r=json.load(open(sys.argv[1])); assert 'SIGTERM' in r['error'], r" "$tmp/term.json"; then
    pass "SIGTERM during the snapshot copy kills the copy and its children, removes the staging dir and leaves the datadir alone"
  else
    fail "SIGTERM during the copy (rc $rc, cp alive $cp_alive): $(cat "$tmp/term.json")"
  fi
else
  kill -KILL "$DRAIN_PID" 2> /dev/null
  fail "the slow cp stub did not start"
fi

new_datadir
drain_in_background STUB_SLOW_START=1 STUB_RECEIVED=1000000 STUB_APPLIED=997000
if wait_file "$tmp/state/starting"; then
  kill -TERM "$DRAIN_PID"
  wait "$DRAIN_PID"
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q old "$tmp/mysql/marker" && [ ! -e "$tmp/mysql.cdc-drain-backup" ] && [ "$(tail -n 1 "$tmp/state/systemctl.log")" = "stop mariadb" ] \
     && python3 -I -c "import json,sys; r=json.load(open(sys.argv[1])); assert 'SIGTERM' in r['error'] and r['restored_datadir'] is True, r" "$tmp/term.json"; then
    pass "SIGTERM after the datadir swap, while the server starts, stops it and puts the previous datadir back"
  else
    fail "SIGTERM after the swap (rc $rc): $(cat "$tmp/term.json")"
  fi
else
  kill -KILL "$DRAIN_PID" 2> /dev/null
  fail "the drain did not reach the server start"
fi

if [ "$FAILED" -eq 0 ]; then echo "== OK: drain_node checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
