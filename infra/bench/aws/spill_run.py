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


def stretches(samples):
    out = []
    start_t, value, last_t = None, None, None
    for t, applied in samples:
        if value is None or applied != value:
            if value is not None:
                out.append((start_t, last_t))
            start_t, value = t, applied
        last_t = t
    if value is not None:
        out.append((start_t, last_t))
    return out


def still_value(s, writing):
    applied = s.get("Duckdb_cdc_applied")
    waiting = (writing
               or s.get("Duckdb_cdc_backlog_records", "0") not in ("0", "")
               or s.get("Duckdb_cdc_pending_records", "0") not in ("0", "")
               or s.get("Duckdb_cdc_buffered_records", "0") not in ("0", "")
               or s.get("Duckdb_cdc_received", applied) != applied)
    return applied if waiting else ("idle", applied, id(s))


def overlap(a, b, intervals):
    return sum(max(0.0, min(b, e) - max(a, s)) for s, e in intervals)


SIZE = re.compile(r"\(([\d.]+) (bytes|KiB|MiB|GiB|TiB)/([\d.]+) (bytes|KiB|MiB|GiB|TiB) used\)")
UNIT = {"bytes": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30, "TiB": 1 << 40}


def cap_limits(messages):
    return [float(m.group(3)) * UNIT[m.group(4)] for msg in messages for m in SIZE.finditer(msg)]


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
    window_ran = ctx.get("window_ran", True)
    times = read_times(find(args.dir, "ch.times"))
    start, end = times.get("start"), times.get("end")
    has_window = start is not None and end is not None
    if not has_window:
        start = start or 0
        end = end or start
    driver_end = end
    if ctx.get("measure_s"):
        end = min(end, start + float(ctx["measure_s"]) + float(ctx.get("interval_s", 5)))
    interval = float(ctx.get("interval_s", 5))
    stall_s = float(ctx.get("stall_s", 60))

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
    pauses = [(float(g["start"]), float(g.get("end", g["start"] + 120))) for g in snapshots if "start" in g]
    in_window = [s for s in snapshots if s["in_window"]]

    rows = read_samples(find(args.dir, "cdc.jsonl"))
    statuses_all = [r for r in rows if isinstance(r.get("s"), dict)]
    erred = [r["t"] for r in statuses_all if r["s"].get("Duckdb_cdc_state") == "ERROR"]
    first_error = min(erred) if erred else None
    if first_error is None:
        cdc_phase = ctx.get("cdc_error_detected") or ""
    elif not has_window or first_error < start:
        cdc_phase = "warmup"
    elif first_error <= end:
        cdc_phase = "window"
    else:
        cdc_phase = "after_window"
    cdc_error = bool(ctx.get("cdc_error")) or first_error is not None

    window = [r for r in rows if start <= r.get("t", 0) <= end]
    statuses = [r for r in window if isinstance(r.get("s"), dict)]
    writers_end = min(driver_end, start + float(ctx.get("measure_s") or 0)) if has_window else start
    ch = parse_driver(find(args.dir, "ch.out"))
    new_order = ch["new_order_intervals"]
    writer_signal = "new_order" if new_order else "window"

    def writing(t):
        if not (start <= t <= writers_end):
            return False
        if not new_order:
            return True
        return any(n > 0 and tl - interval < t <= tl for tl, n in new_order)

    sampled = [(r["t"], still_value(r["s"], writing(r["t"]))) for r in statuses if r["s"].get("Duckdb_cdc_applied") not in (None, "")]
    applied = [(t, v) for t, v in sampled if first_error is None or t < first_error]
    if applied:
        tail_value = applied[-1][1]
        for r in statuses_all:
            t, v = r["t"], still_value(r["s"], writing(r["t"]))
            if t <= end or r["s"].get("Duckdb_cdc_applied") in (None, "") or (first_error is not None and t >= first_error):
                continue
            applied.append((t, v))
            if v != tail_value:
                break
    runs = stretches(applied)
    raw = [(a, b, b - a) for a, b in runs]
    corrected = [(a, b, (b - a) - overlap(a, b, pauses)) for a, b in runs]
    longest_raw = max(raw, key=lambda x: x[2], default=(None, None, 0.0))
    longest = max(corrected, key=lambda x: x[2], default=(None, None, 0.0))
    if longest[0] is None:
        new_order_in_longest = None
    else:
        new_order_in_longest = sum(n for tl, n in new_order if tl > longest[0] and tl - interval < longest[1])
    over = [{"start": a, "seconds": round(d, 1), "raw_seconds": round(b - a, 1)} for a, b, d in corrected if d >= stall_s]

    gaps = [b["t"] - a["t"] for a, b in zip(window, window[1:])]
    status_gaps = [b - a for (a, _), (b, _) in zip(sampled, sampled[1:])]
    paused = overlap(start, end, pauses)
    expected = max(1, int((end - start - paused) / interval))
    if window_ran and has_window and len(sampled) < 0.5 * expected:
        problems.append("%d counter samples in the window, %d expected outside gdb pauses" % (len(sampled), expected))
    if window_ran and not has_window:
        problems.append("the measured window has no start or end (ch.times)")

    ages = []
    for r in statuses:
        ts = number(r["s"].get("Duckdb_cdc_applied_commit_timestamp"))
        if ts and ts > 0:
            ages.append(max(0.0, r["t"] - ts))
    in_win = [(r["t"], r["s"].get("Duckdb_cdc_applied")) for r in statuses
              if r["s"].get("Duckdb_cdc_applied") not in (None, "") and (first_error is None or r["t"] < first_error)]
    first = number(in_win[0][1]) if in_win else None
    last = number(in_win[-1][1]) if in_win else None
    span = in_win[-1][0] - in_win[0][0] if len(in_win) > 1 else 0
    tmp = [r.get("tmp_kb", 0) for r in window]
    db = [r.get("db_bytes", 0) for r in window]
    before = [r for r in rows if r.get("t", 0) <= start]
    at_start = before[-1] if before else (window[0] if window else None)
    states = sorted({r["s"].get("Duckdb_cdc_state", "") for r in statuses} - {""})
    cdc_errors = sorted({r["s"].get("Duckdb_cdc_error", "") for r in statuses_all} - {""})
    status_failures = sum(1 for r in window if "err" in r)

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
    cancelled = sum(1 for t, msg in ap_messages if "context canceled" in msg or ("invalid connection" in msg and t >= driver_end - 2))
    kinds = {}
    for _t, msg in ap_messages:
        key = re.sub(r"\d+", "N", QUERY_ERROR.sub("", msg.split("\n")[0]))[:120].strip()
        kinds[key] = kinds.get(key, 0) + 1
    if window_ran and ch["tpmc"] is None:
        problems.append("go-tpc left no tpmC summary (ch.out)")
    intervals = [n * 60.0 / interval for _t, n in ch["new_order_intervals"]]
    limits = cap_limits([msg for _t, msg in ap_messages] + cdc_errors + [ctx.get("cdc_error_message") or ""])

    catchup_timeout = bool(ctx.get("catchup_timeout"))
    catchup_phase = ctx.get("catchup_timeout_phase") or ""
    driver_problem = ctx.get("driver_problem") or ""
    stall = longest[2] >= stall_s
    measured = bool(window_ran and has_window)
    catchup_outcome = ""
    catchup_longest = 0.0
    if catchup_timeout and catchup_phase == "after_window":
        post = [r for r in statuses_all if r["t"] > writers_end and (first_error is None or r["t"] < first_error)
                and r["s"].get("Duckdb_cdc_applied") not in (None, "")]
        tail = [r for r in post if r["t"] >= post[-1]["t"] - stall_s] if post else []
        counters = [(number(r["s"].get("Duckdb_cdc_received")), number(r["s"].get("Duckdb_cdc_applied"))) for r in tail]
        advanced = len(counters) > 1 and (counters[-1][0] > counters[0][0] or counters[-1][1] > counters[0][1])
        post_runs = stretches([(r["t"], still_value(r["s"], False)) for r in post])
        catchup_longest = max([(b - a) - overlap(a, b, pauses) for a, b in post_runs], default=0.0)
        catchup_outcome = "stalled" if (not advanced or catchup_longest >= stall_s) else "slow"
    stopped = measured and (stall or cdc_phase == "window" or catchup_outcome == "stalled")
    if not window_ran and not (cdc_error or catchup_timeout or driver_problem):
        problems.append("the measured window did not run")
    if driver_problem.startswith("window"):
        problems.append("the go-tpc driver of the window ended with %s" % driver_problem)

    result = {
        "label": args.label,
        "variant": ctx["variant"],
        "block": ctx["block"],
        "run": ctx["run"],
        "order": ctx["order"],
        "stand_id": ctx.get("stand_id", ""),
        "prefix": ctx.get("prefix", "spill"),
        "cap_bytes": ctx["cap_bytes"],
        "cap_effective_bytes": max(limits) if limits else None,
        "settings": ctx.get("settings", {}),
        "window": {"start": start, "end": end, "seconds": end - start, "driver_end": driver_end},
        "measured": measured,
        "samples": len(sampled),
        "samples_expected": expected,
        "status_failures": status_failures,
        "max_sample_gap_s": round(max(gaps + status_gaps, default=0.0), 1),
        "stall_threshold_s": stall_s,
        "stopped": stopped,
        "stall": stall,
        "longest_still_s": round(longest[2], 1),
        "longest_still_start": longest[0],
        "stall_raw": longest_raw[2] >= stall_s,
        "longest_still_raw_s": round(longest_raw[2], 1),
        "gdb_pause_s_in_window": round(paused, 1),
        "still_stretches_over_threshold": over,
        "cdc_error": cdc_error,
        "cdc_error_phase": cdc_phase if cdc_error else "",
        "cdc_error_in_window": cdc_phase == "window",
        "cdc_error_at_s": round(first_error - start, 1) if first_error is not None and has_window else None,
        "cdc_error_message": ctx.get("cdc_error_message") or (cdc_errors[0] if cdc_errors else ""),
        "catchup_timeout": catchup_timeout,
        "catchup_timeout_phase": catchup_phase,
        "catchup_outcome": catchup_outcome,
        "catchup_longest_still_s": round(catchup_longest, 1),
        "final_binlog_at": ctx.get("final_binlog_at"),
        "final_received_at": ctx.get("final_received_at"),
        "writer_signal": writer_signal,
        "new_order_during_longest_still": new_order_in_longest,
        "leftover_queries": ctx.get("leftover_queries"),
        "driver_problem": driver_problem,
        "data_age_mean_s": round(sum(ages) / len(ages), 1) if ages else None,
        "data_age_max_s": round(max(ages), 1) if ages else None,
        "tmp_kb_at_window_start": at_start.get("tmp_kb") if at_start else None,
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
        "gdb_seconds_in_window": round(paused, 1),
        "pre_catchup_s": ctx.get("pre_catchup_s"),
        "warm_catchup_s": ctx.get("warm_catchup_s"),
        "catchup_s": ctx.get("catchup_s"),
        "catchup_ok": ctx.get("catchup_ok"),
        "killed_queries": ctx.get("killed_queries"),
        "tmp_after_kb": ctx.get("tmp_after_kb"),
        "params": {k: ctx.get(k) for k in ("warehouses", "tp_threads", "ap_threads", "warmup_s", "measure_s", "interval_s", "snapshot_still_s", "catchup_timeout_s", "q15_view", "ch_queries")},
    }
    if problems:
        result["error"] = "; ".join(problems)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(result, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return 3 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
