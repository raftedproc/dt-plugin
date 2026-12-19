#!/usr/bin/env python3
import glob
import json
import os
import subprocess
import sys
import time


def status():
    try:
        out = subprocess.run(["mariadb", "-NBe", "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"],
                             capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        return None, "status query timed out"
    if out.returncode != 0:
        return None, out.stderr.strip()[:200]
    values = {}
    for line in out.stdout.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2:
            values[parts[0]] = parts[1]
    return values, ""


def dir_kb(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_blocks * 512
            except OSError:
                pass
    return total // 1024


def db_bytes(datadir):
    total = 0
    for path in glob.glob(os.path.join(datadir, "*.duckdb*")) + glob.glob(os.path.join(datadir, "__duckdb*")):
        try:
            total += os.path.getsize(path)
        except OSError:
            pass
    return total


def writers_until(path):
    try:
        with open(path) as handle:
            return float(handle.read().strip() or 0)
    except (OSError, ValueError):
        return 0.0


def server_pid():
    out = subprocess.run(["pgrep", "-x", "mariadbd"], capture_output=True, text=True)
    pids = out.stdout.split()
    return pids[0] if pids else ""


def main():
    outdir, interval, still_s, gdb_max, gdb_gap, deadline_s, tmpdir, datadir = sys.argv[1:9]
    interval = float(interval)
    still_s = float(still_s)
    gdb_max = int(gdb_max)
    gdb_gap = float(gdb_gap)
    deadline = time.time() + float(deadline_s)
    stop_file = os.path.join(outdir, "stop")
    armed_file = os.path.join(outdir, "armed")
    samples = open(os.path.join(outdir, "cdc.jsonl"), "a", buffering=1)
    events = open(os.path.join(outdir, "sampler.log"), "a", buffering=1)
    events.write("%d start interval=%s still=%s gdb_max=%d gdb_gap=%s tmpdir=%s\n"
                 % (time.time(), interval, still_s, gdb_max, gdb_gap, tmpdir))
    last_applied = None
    still_since = None
    gdb_count = 0
    last_gdb = 0.0
    gdb_proc = None
    gdb_started = 0.0
    start = time.monotonic()
    while time.time() < deadline and not os.path.exists(stop_file):
        now = time.time()
        values, err = status()
        row = {"t": round(now, 3), "tmp_kb": dir_kb(tmpdir), "db_bytes": db_bytes(datadir)}
        if values is None:
            row["err"] = err
        else:
            row["s"] = values
            applied = values.get("Duckdb_cdc_applied")
            if applied != last_applied:
                last_applied = applied
                still_since = now
            waiting = (values.get("Duckdb_cdc_backlog_records", "0") not in ("0", "")
                       or values.get("Duckdb_cdc_pending_records", "0") not in ("0", "")
                       or values.get("Duckdb_cdc_buffered_records", "0") not in ("0", "")
                       or values.get("Duckdb_cdc_received") != applied
                       or now <= writers_until(armed_file))
            if not waiting:
                still_since = now
        samples.write(json.dumps(row, sort_keys=True) + "\n")
        if gdb_proc is not None and gdb_proc.poll() is not None:
            events.write("%d gdb end n=%d rc=%d seconds=%.1f\n" % (time.time(), gdb_count, gdb_proc.returncode, time.time() - gdb_started))
            gdb_proc = None
        if (gdb_proc is None and still_since is not None and now - still_since >= still_s and os.path.exists(armed_file)
                and gdb_count < gdb_max and now - last_gdb >= gdb_gap):
            pid = server_pid()
            if pid:
                gdb_count += 1
                last_gdb = now
                gdb_started = time.time()
                path = os.path.join(outdir, "gdb_%d.txt" % int(now))
                events.write("%d gdb start n=%d still_s=%.1f file=%s\n" % (now, gdb_count, now - still_since, os.path.basename(path)))
                try:
                    gdb_proc = subprocess.Popen(
                        ["timeout", "120", "gdb", "-p", pid, "-batch", "-ex", "set pagination off",
                         "-ex", "thread apply all bt 14"],
                        stdout=open(path, "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
                except OSError as exc:
                    events.write("%d gdb end n=%d rc=-1 seconds=0.0 error=%s\n" % (time.time(), gdb_count, exc))
                    gdb_proc = None
        tick = int((time.monotonic() - start) / interval) + 1
        delay = start + tick * interval - time.monotonic()
        if delay > 0:
            time.sleep(delay)
    if gdb_proc is not None:
        gdb_proc.wait()
        events.write("%d gdb end n=%d rc=%d seconds=%.1f\n" % (time.time(), gdb_count, gdb_proc.returncode, time.time() - gdb_started))
    events.write("%d stop\n" % time.time())


if __name__ == "__main__":
    main()
