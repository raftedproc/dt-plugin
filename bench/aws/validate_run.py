#!/usr/bin/env python3
import argparse
import csv
import fnmatch
import glob
import json
import os
import sys


def load_metrics(path):
    rows = {}
    if not path or not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            rows.setdefault(row["metric"], {})[row["node"]] = {
                key: float(row[key]) for key in ("samples", "p50", "p95", "p99", "max")
            }
    return rows


def harness_runs(directory):
    found = []
    if not directory or not os.path.isdir(directory):
        return found
    for root, _dirs, files in os.walk(directory):
        if "meta.json" in files:
            found.append(root)
    return sorted(found)


def sysbench_tps(run_dir):
    path = os.path.join(run_dir, "summary.csv")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            if row["metric"] == "tps" and row["window"] == "measure" and row["scope"] == "sysbench" and row["value"]:
                return float(row["value"])
    return None


def release_epoch(run_dir):
    path = os.path.join(run_dir, "events.jsonl")
    if not os.path.exists(path):
        return None
    found = None
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if event.get("event") == "release":
                found = float(event["epoch"])
    return found


def role_tps(directory):
    values = []
    for root, _dirs, files in os.walk(directory):
        if "summary.json" in files and "meta.json" not in files:
            try:
                data = json.load(open(os.path.join(root, "summary.json"), encoding="utf-8"))
            except ValueError:
                continue
            tps = data.get("sysbench", {}).get("tps")
            if tps is not None:
                values.append(float(tps))
    return values


def has_files(directory, pattern):
    for _root, _dirs, files in os.walk(directory):
        if any(fnmatch.fnmatch(name, pattern) for name in files):
            return True
    return False


def pauses(run_dir, threshold):
    path = os.path.join(run_dir, "samples.csv")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as handle:
        rows = [{k.lower(): v for k, v in row.items()} for row in csv.DictReader(handle)]
    released = release_epoch(run_dir)
    if released is not None and rows and "epoch" in rows[0]:
        rows = [row for row in rows if float(row["epoch"]) >= released]
    if not rows or "duckdb_cdc_applied" not in rows[0] or "epoch" not in rows[0]:
        return None
    result = {"max_sample_gap_s": 0.0, "stalls": [], "samples": len(rows)}
    prev = None
    streak = 0
    streak_start = None
    for row in rows:
        epoch = float(row["epoch"])
        if prev is not None:
            result["max_sample_gap_s"] = max(result["max_sample_gap_s"], epoch - prev["epoch"])
            moved = float(row["duckdb_cdc_applied"] or 0) - float(prev["applied"])
            backlog = float(row.get("duckdb_cdc_backlog_records") or 0)
            if moved <= 0 and backlog > 0:
                if streak == 0:
                    streak_start = prev["epoch"]
                streak = epoch - streak_start
            else:
                if streak > threshold:
                    result["stalls"].append({"start": streak_start, "seconds": streak})
                streak = 0
        prev = {"epoch": epoch, "applied": row["duckdb_cdc_applied"] or 0}
    if streak > threshold:
        result["stalls"].append({"start": streak_start, "seconds": streak})
    result["stall_count"] = len(result["stalls"])
    result["stall_max_s"] = max([s["seconds"] for s in result["stalls"]], default=0.0)
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--dir", default="")
    ap.add_argument("--metrics-csv", default="")
    ap.add_argument("--roles", default="")
    ap.add_argument("--window-sec", type=float, default=0)
    ap.add_argument("--rate", type=float, default=0)
    ap.add_argument("--min-tps-pct", type=float, default=97)
    ap.add_argument("--max-steal", type=float, default=2.0)
    ap.add_argument("--max-client-cpu", type=float, default=85.0)
    ap.add_argument("--io-util", type=float, default=90.0)
    ap.add_argument("--min-coverage", type=float, default=0.9)
    ap.add_argument("--pause-threshold", type=float, default=2.0)
    ap.add_argument("--require-metrics", type=int, default=1)
    ap.add_argument("--require-runs", type=int, default=0)
    ap.add_argument("--require-files", default="")
    ap.add_argument("--dir-prefix", default="")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    roles = dict(item.split("=", 1) for item in args.roles.split(",") if "=" in item)
    reasons, notes = [], []
    verdict = "valid"

    runs = harness_runs(args.dir)
    if args.dir_prefix:
        for extra in sorted(glob.glob(args.dir_prefix + "*")):
            runs.extend(r for r in harness_runs(extra) if r not in runs)
    ceiling = False
    not_flat = False
    for run_dir in runs:
        meta = json.load(open(os.path.join(run_dir, "meta.json"), encoding="utf-8"))
        name = os.path.relpath(run_dir, os.path.dirname(args.dir))
        if str(meta.get("ceiling_hit", "")) == "1":
            ceiling = True
            notes.append("%s: the requested rate is above what the source delivers (sysbench stopped, ceiling)" % name)
        elif str(meta.get("steady_flat", "")) == "0":
            not_flat = True
            notes.append("%s: the backlog did not stay flat at the set rate: the rate does not hold" % name)
        elif meta.get("status") != "ok":
            reasons.append("harness status of %s is %s" % (name, meta.get("status")))
    if args.require_runs and len(runs) < args.require_runs:
        reasons.append("%d harness run(s) found in %s, %d expected: the step left no result" % (len(runs), args.dir, args.require_runs))
    if args.require_files and not has_files(args.dir, args.require_files):
        reasons.append("no result file matching %s in %s: the step left no result" % (args.require_files, args.dir))
    tps_values = [t for t in (sysbench_tps(r) for r in runs) if t is not None]
    if not runs:
        tps_values = role_tps(args.dir)
    achieved = sum(tps_values) / len(tps_values) if tps_values else None
    if args.rate and tps_values and min(tps_values) < args.rate * args.min_tps_pct / 100.0:
        notes.append("source delivered %.0f tx/s (lowest run) of the requested %.0f: ceiling, not a headroom verdict" % (min(tps_values), args.rate))
        ceiling = True
    if args.rate and not tps_values and not ceiling:
        reasons.append("the achieved rate could not be read from %s: the step left no sysbench result" % args.dir)

    metrics = load_metrics(args.metrics_csv)
    if not metrics:
        if args.require_metrics:
            reasons.append("no metrics report for the window")
    else:
        def per_role(metric):
            out = {}
            for node, stats in metrics.get(metric, {}).items():
                out[roles.get(node, node)] = stats
            return out

        for role, stats in per_role("cpu_steal_pct").items():
            if stats["p95"] > args.max_steal:
                reasons.append("steal on %s: p95 %.2f%% > %.1f%%" % (role, stats["p95"], args.max_steal))
        client = per_role("cpu_busy_pct").get("client")
        if client and client["p95"] > args.max_client_cpu:
            reasons.append("load generator saturated: client cpu p95 %.0f%% > %.0f%%" % (client["p95"], args.max_client_cpu))
        for role, stats in per_role("disk_util_pct").items():
            if role in ("source", "replica") and stats["p50"] > args.io_util:
                notes.append("%s disk util p50 %.0f%%: io bound, do not attribute the limit to the engine" % (role, stats["p50"]))
        if args.window_sec:
            for node, stats in metrics.get("cpu_busy_pct", {}).items():
                if stats["samples"] < args.min_coverage * args.window_sec:
                    reasons.append("metrics gap on %s: %d samples for a %.0f s window" % (roles.get(node, node), stats["samples"], args.window_sec))
        for metric in ("cdc_spool_gib", "duckdb_db_gib", "duckdb_wal_gib", "mariadbd_rss_gib"):
            for role, stats in per_role(metric).items():
                notes.append("%s %s max %.2f" % (role, metric, stats["max"]))

    pause_info = []
    for run_dir in runs:
        info = pauses(run_dir, args.pause_threshold)
        if info and info.get("max_sample_gap_s", 0) > 5:
            reasons.append("sampler gap %.1f s in %s: pause analysis is unreliable" % (info["max_sample_gap_s"], os.path.relpath(run_dir, os.path.dirname(args.dir))))
        if info:
            pause_info.append({"run": os.path.relpath(run_dir, os.path.dirname(args.dir)), **info})
    if ceiling:
        verdict = "ceiling"
    if not_flat and not ceiling:
        verdict = "not_flat"
    if reasons:
        verdict = "invalid"
    result = {"label": args.label, "verdict": verdict, "reasons": reasons, "notes": notes,
              "achieved_tps": achieved, "pauses": pause_info}
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(result, handle, indent=2, sort_keys=True)
        handle.write("\n")
    print("%s %s" % (args.label, verdict))
    for text in reasons + notes:
        print("  - " + text)
    return 10 if verdict == "invalid" else 0


if __name__ == "__main__":
    sys.exit(main())
