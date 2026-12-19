#!/usr/bin/env python3
import argparse
import glob
import json
import os
import re
import sys

LINE = re.compile(r"^(\d+) (.*)$")
STAT = re.compile(r"^\[(Current|Summary)\] (\S+)\s+- (.*)$")
COUNT = re.compile(r"Count: (\d+)")
TPMC = re.compile(r"^tpmC: ([\d.]+)")
ERROR = re.compile(r"execute run failed, err (.*)$")
QUERY_ERROR = re.compile(r"execute query (q\d+) failed")
GDB = re.compile(r"^(\d+) gdb (start|end) n=(\d+)(.*)$")


def find(base, name):
    hits = sorted(glob.glob(os.path.join(base, "**", name), recursive=True))
    return hits[0] if hits else None


def read_times(path):
    out = {}
    if path and os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            parts = line.split()
            if len(parts) == 2 and parts[1].isdigit():
                out[parts[0]] = int(parts[1])
    return out


def number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def read_samples(path):
    rows = []
    if not path or not os.path.exists(path):
        return rows
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except ValueError:
            continue
    rows.sort(key=lambda r: r.get("t", 0))
    return rows


def still_stretches(samples, threshold):
    longest, longest_start, stalls = 0.0, None, []
    start_t, value, last_t = None, None, None
    for t, applied in samples:
        if value is None or applied != value:
            if value is not None and last_t - start_t >= threshold:
                stalls.append({"start": start_t, "seconds": round(last_t - start_t, 1)})
            start_t, value = t, applied
        last_t = t
        if last_t - start_t > longest:
            longest, longest_start = last_t - start_t, start_t
    if value is not None and last_t - start_t >= threshold:
        stalls.append({"start": start_t, "seconds": round(last_t - start_t, 1)})
    return longest, longest_start, stalls


def parse_driver(path):
    out = {"lines": 0, "current": {}, "summary": {}, "tpmc": None, "errors": [], "new_order_intervals": []}
    if not path or not os.path.exists(path):
        return out
    continued = False
    for raw in open(path, encoding="utf-8", errors="replace"):
        m = LINE.match(raw.rstrip("\n"))
        if not m:
            continue
        out["lines"] += 1
        t, text = int(m.group(1)), m.group(2)
        if continued and not text.startswith("["):
            et, msg = out["errors"][-1]
            out["errors"][-1] = (et, msg + "\n" + text)
            continue
        continued = False
        s = STAT.match(text)
        if s:
            kind, op, rest = s.group(1), s.group(2), s.group(3)
            c = COUNT.search(rest)
            if c:
                n = int(c.group(1))
                bucket = out["current"] if kind == "Current" else out["summary"]
                bucket[op] = bucket.get(op, 0) + n
                if kind == "Current" and op == "NEW_ORDER":
                    out["new_order_intervals"].append((t, n))
            continue
        tp = TPMC.match(text)
        if tp:
            out["tpmc"] = float(tp.group(1))
            continue
        e = ERROR.search(text)
        if e:
            out["errors"].append((t, e.group(1)))
            continued = True
    return out


def query_ops(counts):
    ok, err, per = 0, 0, {}
    for op, n in counts.items():
        name = op[:-4] if op.endswith("_ERR") else op
        if not re.fullmatch(r"Q\d+", name):
            continue
        slot = per.setdefault(name.lower(), {"ok": 0, "errors": 0})
        if op.endswith("_ERR"):
            err += n
            slot["errors"] += n
        else:
            ok += n
            slot["ok"] += n
    return ok, err, per


def tp_errors(counts):
    return sum(n for op, n in counts.items() if op.endswith("_ERR") and not re.fullmatch(r"Q\d+_ERR", op))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--label", required=True)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    ctx = json.load(open(os.path.join(args.dir, "context.json"), encoding="utf-8"))
    problems = []
    times = read_times(find(args.dir, "ch.times"))
    start, end = times.get("start"), times.get("end")
    if start is None or end is None:
        problems.append("the measured window has no start or end (ch.times)")
        start = start or 0
        end = end or start
    interval = float(ctx.get("interval_s", 5))
    stall_s = float(ctx.get("stall_s", 60))

    rows = read_samples(find(args.dir, "cdc.jsonl"))
    window = [r for r in rows if start <= r.get("t", 0) <= end]
    statuses = [r for r in window if isinstance(r.get("s"), dict)]
    sampled = [(r["t"], r["s"].get("Duckdb_cdc_applied")) for r in statuses if r["s"].get("Duckdb_cdc_applied") not in (None, "")]
    erred = [r["t"] for r in rows if isinstance(r.get("s"), dict) and r["s"].get("Duckdb_cdc_state") == "ERROR"]
    first_error = min(erred) if erred else None
    applied = [(t, v) for t, v in sampled if first_error is None or t < first_error]
    gaps = [b["t"] - a["t"] for a, b in zip(window, window[1:])]
    status_gaps = [b - a for (a, _), (b, _) in zip(sampled, sampled[1:])]
    expected = max(1, int((end - start) / interval))
    if len(sampled) < 0.5 * expected:
        problems.append("%d counter samples in the window, %d expected" % (len(sampled), expected))

    longest, longest_start, stalls = still_stretches(applied, stall_s)
    ages = []
    for r in statuses:
        ts = number(r["s"].get("Duckdb_cdc_applied_commit_timestamp"))
        if ts and ts > 0:
            ages.append(max(0.0, r["t"] - ts))
    first = number(applied[0][1]) if applied else None
    last = number(applied[-1][1]) if applied else None
    span = applied[-1][0] - applied[0][0] if len(applied) > 1 else 0
    tmp = [r.get("tmp_kb", 0) for r in window]
    db = [r.get("db_bytes", 0) for r in window]
    states = sorted({r["s"].get("Duckdb_cdc_state", "") for r in statuses} - {""})
    cdc_errors = sorted({r["s"].get("Duckdb_cdc_error", "") for r in rows if isinstance(r.get("s"), dict)} - {""})
    status_failures = sum(1 for r in window if "err" in r)
    cdc_error = bool(ctx.get("cdc_error")) or first_error is not None

    gdb = {}
    log_path = find(args.dir, "sampler.log")
    if log_path:
        for line in open(log_path, encoding="utf-8"):
            m = GDB.match(line.strip())
            if not m:
                continue
            slot = gdb.setdefault(int(m.group(3)), {"n": int(m.group(3))})
            slot[m.group(2)] = int(m.group(1))
            rc = re.search(r"rc=(-?\d+)", m.group(4))
            if rc:
                slot["rc"] = int(rc.group(1))
            fm = re.search(r"file=(\S+)", m.group(4))
            if fm:
                slot["file"] = fm.group(1)
    snapshots = sorted(gdb.values(), key=lambda g: g.get("start", 0))
    for snap in snapshots:
        path = find(args.dir, snap.get("file", "-")) if snap.get("file") else None
        text = open(path, encoding="utf-8", errors="replace").read() if path else ""
        snap["threads"] = len(re.findall(r"^Thread \d+ ", text, re.M))
        snap["evict_frames"] = len(re.findall(r"EvictBlocks|WriteTemporaryBuffer", text))
        snap["in_window"] = start <= snap.get("start", 0) <= end
    in_window = [s for s in snapshots if s["in_window"]]

    ch = parse_driver(find(args.dir, "ch.out"))
    counts = ch["summary"] or ch["current"]
    measured_ok, measured_err, per_query = query_ops(counts)
    ap_messages = [(t, msg) for t, msg in ch["errors"] if QUERY_ERROR.search(msg)]
    for slot in per_query.values():
        slot["attempts"] = slot.pop("ok") + slot.pop("errors")
        slot["errors"] = 0
    for _t, msg in ap_messages:
        slot = per_query.setdefault(QUERY_ERROR.search(msg).group(1), {"attempts": 0, "errors": 0})
        slot["errors"] += 1
    queries = measured_ok + measured_err
    query_errors = len(ap_messages)
    max_temp = sum(1 for _t, msg in ap_messages if "max_temp_directory_size" in msg or "failed to offload data block" in msg)
    cancelled = sum(1 for t, msg in ap_messages if "context canceled" in msg or ("invalid connection" in msg and t >= end - 2))
    kinds = {}
    for _t, msg in ap_messages:
        key = re.sub(r"\d+", "N", QUERY_ERROR.sub("", msg.split("\n")[0]))[:120].strip()
        kinds[key] = kinds.get(key, 0) + 1
    if ch["tpmc"] is None:
        problems.append("go-tpc left no tpmC summary (ch.out)")
    intervals = [n * 60.0 / interval for _t, n in ch["new_order_intervals"]]

    result = {
        "label": args.label,
        "variant": ctx["variant"],
        "block": ctx["block"],
        "run": ctx["run"],
        "order": ctx["order"],
        "cap_bytes": ctx["cap_bytes"],
        "settings": ctx.get("settings", {}),
        "window": {"start": start, "end": end, "seconds": end - start},
        "samples": len(sampled),
        "cdc_error": cdc_error,
        "cdc_error_phase": ctx.get("cdc_error_phase") or ("window" if first_error is not None and first_error <= end else ("after" if first_error is not None else "")),
        "cdc_error_at_s": round(first_error - start, 1) if first_error is not None and start else None,
        "cdc_error_message": ctx.get("cdc_error_message") or (cdc_errors[0] if cdc_errors else ""),
        "status_failures": status_failures,
        "max_sample_gap_s": round(max(gaps + status_gaps, default=0.0), 1),
        "stall_threshold_s": stall_s,
        "longest_still_s": round(longest, 1),
        "longest_still_start": longest_start,
        "still_stretches_over_threshold": stalls,
        "stall": longest >= stall_s,
        "data_age_mean_s": round(sum(ages) / len(ages), 1) if ages else None,
        "data_age_max_s": round(max(ages), 1) if ages else None,
        "peak_tmp_gib": round(max(tmp, default=0) / 1048576.0, 2),
        "duckdb_file_gib_end": round(db[-1] / 1073741824.0, 2) if db else None,
        "applied_tps": round((last - first) / span, 1) if span and first is not None and last is not None else None,
        "tpmc": ch["tpmc"],
        "tpmc_interval_min": round(min(intervals), 0) if intervals else None,
        "tpmc_interval_max": round(max(intervals), 0) if intervals else None,
        "tp_errors": tp_errors(counts),
        "queries": queries,
        "queries_ok": max(0, queries - query_errors),
        "query_errors": query_errors,
        "query_errors_measured_by_gotpc": measured_err,
        "query_errors_max_temp": max_temp,
        "query_errors_cancelled_at_end": cancelled,
        "query_errors_other": max(0, query_errors - max_temp - cancelled),
        "query_error_kinds": kinds,
        "per_query": per_query,
        "cdc_states": states,
        "cdc_errors": cdc_errors,
        "gdb_snapshots": snapshots,
        "gdb_in_window": len(in_window),
        "gdb_seconds_in_window": sum(max(0, s.get("end", s.get("start", 0)) - s.get("start", 0)) for s in in_window),
        "pre_catchup_s": ctx.get("pre_catchup_s"),
        "warm_catchup_s": ctx.get("warm_catchup_s"),
        "catchup_s": ctx.get("catchup_s"),
        "catchup_ok": ctx.get("catchup_ok"),
        "killed_queries": ctx.get("killed_queries"),
        "tmp_after_kb": ctx.get("tmp_after_kb"),
        "params": {k: ctx.get(k) for k in ("warehouses", "tp_threads", "ap_threads", "warmup_s", "measure_s", "interval_s", "snapshot_still_s")},
    }
    if not cdc_error and not ctx.get("catchup_ok", True):
        problems.append("the replica did not catch up after the run")
    if cdc_error and ctx.get("cdc_error_phase") == "warmup":
        problems = []
    if problems:
        result["error"] = "; ".join(problems)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(result, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return 3 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
