#!/usr/bin/env python3
import argparse
import csv
import glob
import gzip
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

STATE_DIR = os.environ.get("CDC_METRICS_STATE_DIR", "/var/lib/cdc-metrics")
MARKS = os.path.join(STATE_DIR, "marks.log")
VM = os.environ.get("CDC_METRICS_VM", "http://127.0.0.1:8428")
LABEL_RE = re.compile(r"^[A-Za-z0-9_.:+=-]{1,128}$")

SERIES = [
    ("cpu_busy_pct", "%", 'per node, user+system+irq+steal, iowait excluded', '100*(1-sum by(node)(rate(node_cpu_seconds_total{mode=~"idle|iowait"}[5s]))/count by(node)(node_cpu_seconds_total{mode="idle"}))'),
    ("cpu_busiest_core_pct", "%", "busiest single core", '100*(1-min by(node)(sum by(node,cpu)(rate(node_cpu_seconds_total{mode=~"idle|iowait"}[5s]))))'),
    ("cpu_iowait_pct", "%", "average over cores", '100*avg by(node)(rate(node_cpu_seconds_total{mode="iowait"}[5s]))'),
    ("cpu_steal_pct", "%", "average over cores", '100*avg by(node)(rate(node_cpu_seconds_total{mode="steal"}[5s]))'),
    ("mem_available_gib", "GiB", "MemAvailable", "node_memory_MemAvailable_bytes/2^30"),
    ("disk_util_pct", "%", "busiest device", "100*max by(node)(rate(node_disk_io_time_seconds_total[5s]))"),
    ("disk_read_await_ms", "ms", "worst device, only while reads happen", "1000*max by(node)(rate(node_disk_read_time_seconds_total[5s])/(rate(node_disk_reads_completed_total[5s])>0))"),
    ("disk_write_await_ms", "ms", "worst device, only while writes happen", "1000*max by(node)(rate(node_disk_write_time_seconds_total[5s])/(rate(node_disk_writes_completed_total[5s])>0))"),
    ("disk_iops", "1/s", "all devices", "sum by(node)(rate(node_disk_reads_completed_total[5s])+rate(node_disk_writes_completed_total[5s]))"),
    ("disk_read_mbps", "MB/s", "all devices", "sum by(node)(rate(node_disk_read_bytes_total[5s]))/1e6"),
    ("disk_write_mbps", "MB/s", "all devices", "sum by(node)(rate(node_disk_written_bytes_total[5s]))/1e6"),
    ("net_rx_mbps", "MB/s", "all interfaces", "sum by(node)(rate(node_network_receive_bytes_total[5s]))/1e6"),
    ("net_tx_mbps", "MB/s", "all interfaces", "sum by(node)(rate(node_network_transmit_bytes_total[5s]))/1e6"),
    ("mariadbd_rss_gib", "GiB", "resident set", 'sum by(node)(namedprocess_namegroup_memory_bytes{groupname="mariadbd",memtype="resident"})/2^30'),
    ("mariadbd_cpu_cores", "cores", "CPU time rate", 'sum by(node)(rate(namedprocess_namegroup_cpu_seconds_total{groupname="mariadbd"}[5s]))'),
    ("proxysql_rss_gib", "GiB", "resident set", 'sum by(node)(namedprocess_namegroup_memory_bytes{groupname="proxysql",memtype="resident"})/2^30'),
    ("proxysql_cpu_cores", "cores", "CPU time rate", 'sum by(node)(rate(namedprocess_namegroup_cpu_seconds_total{groupname="proxysql"}[5s]))'),
    ("sysbench_cpu_cores", "cores", "CPU time rate", 'sum by(node)(rate(namedprocess_namegroup_cpu_seconds_total{groupname="sysbench"}[5s]))'),
    ("mysql_threads_running", "threads", "Threads_running", "mysql_global_status_threads_running"),
    ("mysql_questions_per_s", "1/s", "Questions", "rate(mysql_global_status_questions[5s])"),
    ("cdc_applied_per_s", "1/s", "Duckdb_cdc_applied rate", "rate(mysql_global_status_duckdb_cdc_applied[5s])"),
    ("cdc_backlog_records", "records", "Duckdb_cdc_backlog_records", "mysql_global_status_duckdb_cdc_backlog_records"),
    ("cdc_apply_lag_s", "s", "Duckdb_cdc_apply_lag_seconds", "mysql_global_status_duckdb_cdc_apply_lag_seconds"),
    ("duckdb_db_gib", "GiB", "database file", '(cdc_file_bytes{path=~".*__duckdb.db"})/2^30'),
    ("duckdb_wal_gib", "GiB", "WAL file", '(cdc_file_bytes{path=~".*__duckdb.db.wal"})/2^30'),
    ("cdc_spool_gib", "GiB", "spool directory", "cdc_spool_bytes/2^30"),
    ("proxysql_client_connections", "conns", "connected clients", "proxysql_client_connections_connected"),
]


def http(path, params=None, data=None, timeout=20):
    url = VM + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    body = urllib.parse.urlencode(data, doseq=True).encode() if isinstance(data, dict) else data
    req = urllib.request.Request(url, data=body)
    return urllib.request.urlopen(req, timeout=timeout)


def query(expr, at=None):
    params = {"query": expr}
    if at is not None:
        params["time"] = at
    with http("/api/v1/query", data=params) as r:
        body = json.load(r)
    if body.get("status") != "success":
        raise RuntimeError(f"query failed: {expr}: {body}")
    return body["data"]["result"]


def query_range(expr, start, end, step=1):
    params = {"query": expr, "start": start, "end": end, "step": step}
    with http("/api/v1/query_range", data=params, timeout=120) as r:
        body = json.load(r)
    if body.get("status") != "success":
        raise RuntimeError(f"query_range failed: {expr}: {body}")
    return body["data"]["result"]


def read_marks():
    rows = []
    if os.path.exists(MARKS):
        with open(MARKS, encoding="utf-8") as fh:
            for line in fh:
                parts = line.rstrip("\n").split("\t")
                if len(parts) == 3:
                    rows.append((int(parts[0]), parts[1], parts[2]))
    return rows


def window(label):
    start = None
    end = None
    for ms, lab, ev in read_marks():
        if lab != label:
            continue
        if ev == "start":
            start, end = ms, None
        elif ev == "end" and start is not None and end is None:
            end = ms
    return start, end


def cmd_mark(args):
    if not LABEL_RE.match(args.label):
        print(f"bad label {args.label!r}", file=sys.stderr)
        return 2
    ms = args.at_ms or int(time.time() * 1000)
    if args.event == "end":
        start, end = window(args.label)
        if start is None or end is not None:
            print(f"no open window for {args.label}", file=sys.stderr)
            return 2
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(MARKS, "a", encoding="utf-8") as fh:
        fh.write(f"{ms}\t{args.label}\t{args.event}\n")
        fh.flush()
        os.fsync(fh.fileno())
    value = 1 if args.event == "start" else 0
    line = f'bench_run{{label="{args.label}"}} {value} {ms}\n'.encode()
    try:
        with http("/api/v1/import/prometheus", data=line, timeout=10):
            pass
    except (urllib.error.URLError, OSError) as exc:
        print(f"WARN mark kept in {MARKS}, series not written: {exc}", file=sys.stderr)
    print(f"marked {args.label} {args.event} {ms}")
    return 0


def percentile(sorted_values, q):
    if not sorted_values:
        return float("nan")
    rank = max(1, math.ceil(q * len(sorted_values)))
    return sorted_values[rank - 1]


def fmt(x):
    if x != x:
        return ""
    return f"{x:.4g}" if abs(x) < 1e6 else f"{x:.0f}"


def cmd_report(args):
    start, end = window(args.label)
    open_window = False
    if start is None:
        print(f"no start mark for {args.label}", file=sys.stderr)
        return 2
    if end is None:
        end = int(time.time() * 1000)
        open_window = True
    s0, e0 = start / 1000.0, end / 1000.0
    rows = []
    for key, unit, note, expr in SERIES:
        per_node = {}
        t = s0
        while t < e0:
            t2 = min(t + 3000, e0)
            for res in query_range(expr, t, t2):
                node = res["metric"].get("node", "?")
                per_node.setdefault(node, {}).update({float(ts): float(v) for ts, v in res["values"] if v not in ("NaN", "Inf", "-Inf")})
            t = t2 + 1
        for node in sorted(per_node):
            vals = sorted(per_node[node].values())
            if not vals:
                continue
            rows.append({
                "metric": key,
                "unit": unit,
                "node": node,
                "samples": len(vals),
                "p50": percentile(vals, 0.50),
                "p95": percentile(vals, 0.95),
                "p99": percentile(vals, 0.99),
                "max": vals[-1],
                "note": note,
            })
    os.makedirs(args.out_dir, exist_ok=True)
    base = os.path.join(args.out_dir, args.label)
    with open(base + ".csv", "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["metric", "unit", "node", "samples", "p50", "p95", "p99", "max"])
        for r in rows:
            w.writerow([r["metric"], r["unit"], r["node"], r["samples"], fmt(r["p50"]), fmt(r["p95"]), fmt(r["p99"]), fmt(r["max"])])
    iso = lambda s: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(s))
    lines = [
        f"# Metrics for run `{args.label}`",
        "",
        f"Window: {iso(s0)} to {iso(e0)} UTC, {e0 - s0:.0f} s" + (" (no end mark, window ends now)" if open_window else ""),
        "",
        "Percentiles are exact nearest-rank values over 1 s samples; rates use a 5 s window.",
        "",
    ]
    current = None
    for r in rows:
        if r["metric"] != current:
            current = r["metric"]
            lines += ["", f"## {current} ({r['unit']}), {r['note']}", "", "| node | samples | p50 | p95 | p99 | max |", "|---|---:|---:|---:|---:|---:|"]
        lines.append(f"| {r['node']} | {r['samples']} | {fmt(r['p50'])} | {fmt(r['p95'])} | {fmt(r['p99'])} | {fmt(r['max'])} |")
    if not rows:
        lines.append("No samples in the window.")
    with open(base + ".md", "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    print(f"report {base}.md {base}.csv rows={len(rows)}")
    return 0 if rows else 1


def cmd_check(args):
    with open(args.config, encoding="utf-8") as fh:
        cfg = json.load(fh)
    failures = []
    out = []
    try:
        with http("/health", timeout=5) as r:
            out.append(f"victoria-metrics health {r.status}")
    except (urllib.error.URLError, OSError) as exc:
        print(f"FAIL victoria-metrics unreachable: {exc}")
        return 1
    now = time.time()
    ups = {}
    for res in query("last_over_time(up[10s])", now):
        ups[(res["metric"].get("job"), res["metric"].get("node"))] = float(res["value"][1])
    stamps = {}
    for res in query("tlast_over_time(up[10s])", now):
        stamps[(res["metric"].get("job"), res["metric"].get("node"))] = float(res["value"][1])
    out.append(f"{'job':10} {'node':10} {'up':3} {'age_s':>6}")
    for job in cfg["jobs"]:
        for t in job["targets"]:
            k = (job["name"], t["node"])
            up = ups.get(k)
            age = now - stamps[k] if k in stamps else None
            ok = up == 1.0 and age is not None and age <= cfg["fresh_seconds"]
            out.append(f"{job['name']:10} {t['node']:10} {'1' if up == 1.0 else '0' if up is not None else '-':3} {'-' if age is None else f'{age:.1f}':>6} {'ok' if ok else 'FAIL'}")
            if not ok:
                failures.append(f"{job['name']}/{t['node']}")
    skew = {}
    for res in query("last_over_time(node_time_seconds[10s])-tlast_over_time(node_time_seconds[10s])", now):
        skew[res["metric"].get("node")] = float(res["value"][1])
    for node, s in sorted(skew.items()):
        bad = abs(s) > cfg["max_clock_offset_seconds"]
        out.append(f"clock skew {node}: {s:+.3f} s {'FAIL' if bad else 'ok'}")
        if bad:
            failures.append(f"clock/{node}")
    node_targets = {t["node"] for j in cfg["jobs"] if j["name"] == "node" for t in j["targets"]}
    for node in sorted(node_targets - set(skew)):
        out.append(f"clock skew {node}: no data FAIL")
        failures.append(f"clock/{node}")
    du = shutil.disk_usage(cfg["data_dir"])
    free_pct = 100.0 * du.free / du.total
    out.append(f"disk {cfg['data_dir']}: {du.free / 2**30:.1f} GiB free, {free_pct:.0f}% {'ok' if free_pct >= cfg['min_free_pct'] else 'FAIL'}")
    if free_pct < cfg["min_free_pct"]:
        failures.append("disk")
    dropped = query("vm_hourly_series_limit_rows_dropped_total+vm_daily_series_limit_rows_dropped_total")
    dropped_total = sum(float(r["value"][1]) for r in dropped)
    out.append(f"series limit drops: {dropped_total:.0f} {'ok' if dropped_total == 0 else 'FAIL'}")
    if dropped_total:
        failures.append("series-limit")
    with http("/api/v1/status/tsdb", timeout=10) as r:
        out.append(f"active series: {json.load(r)['data'].get('totalSeries', '?')}")
    print("\n".join(out))
    if failures:
        print("FAILED: " + ", ".join(failures))
        return 1
    print("OK")
    return 0


def newest(pattern):
    files = [f for f in glob.glob(pattern) if os.path.isfile(f)]
    return max(files, key=os.path.getmtime) if files else None


def cmd_node_check(args):
    failures = []
    units = sorted(os.path.basename(p)[:-8] for p in glob.glob("/etc/systemd/system/cdc-*.service"))
    for unit in units:
        state = subprocess.run(["systemctl", "is-active", unit], capture_output=True, text=True).stdout.strip()
        print(f"{unit} {state}")
        if state != "active":
            failures.append(unit)
    f = newest(os.path.join(args.sar_dir, "sa[0-9]*"))
    if f is None:
        failures.append("no sar file")
    else:
        before = os.path.getsize(f)
        time.sleep(args.wait)
        after = os.path.getsize(f)
        print(f"{f} {before} -> {after} bytes")
        if after <= before:
            failures.append("sar file does not grow")
    if failures:
        print("FAILED: " + ", ".join(failures))
        return 1
    print("OK")
    return 0


def cmd_export(args):
    os.makedirs(args.out_dir, exist_ok=True)
    state = os.path.join(args.out_dir, ".last_end_ms")
    since = 0
    if os.path.exists(state):
        with open(state, encoding="utf-8") as fh:
            since = int(fh.read().strip()) + 1
    end_ms = int(time.time() * 1000)
    name = os.path.join(args.out_dir, f"vm-{since:013d}-{end_ms:013d}.native.gz")
    tmp = name + ".part"
    params = {"match[]": '{__name__!=""}', "start": since / 1000.0, "end": end_ms / 1000.0}
    size = 0
    try:
        with http("/api/v1/export/native", data=params, timeout=600) as r, gzip.open(tmp, "wb", compresslevel=3) as out:
            while True:
                chunk = r.read(1 << 20)
                if not chunk:
                    break
                size += len(chunk)
                out.write(chunk)
    except (urllib.error.URLError, OSError) as exc:
        if os.path.exists(tmp):
            os.remove(tmp)
        print(f"export failed: {exc}", file=sys.stderr)
        return 1
    if size == 0:
        os.remove(tmp)
        print("nothing new")
        return 0
    os.replace(tmp, name)
    with open(state, "w", encoding="utf-8") as fh:
        fh.write(str(end_ms))
    print(f"exported {name} {size} bytes")
    return 0


def main():
    p = argparse.ArgumentParser(prog="cdc-metrics")
    sub = p.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("mark")
    m.add_argument("label")
    m.add_argument("event", choices=["start", "end"])
    m.add_argument("--at-ms", type=int, default=0)
    m.set_defaults(fn=cmd_mark)
    r = sub.add_parser("report")
    r.add_argument("label")
    r.add_argument("--out-dir", default=os.path.join(STATE_DIR, "reports"))
    r.set_defaults(fn=cmd_report)
    c = sub.add_parser("check")
    c.add_argument("--config", default="/etc/cdc-metrics/targets.json")
    c.set_defaults(fn=cmd_check)
    n = sub.add_parser("node-check")
    n.add_argument("--sar-dir", default="/var/log/cdc-metrics/sar")
    n.add_argument("--wait", type=float, default=3)
    n.set_defaults(fn=cmd_node_check)
    e = sub.add_parser("export")
    e.add_argument("--out-dir", default=os.path.join(STATE_DIR, "export"))
    e.set_defaults(fn=cmd_export)
    args = p.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
