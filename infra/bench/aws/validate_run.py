#!/usr/bin/env python3
import argparse
import csv
import fnmatch
import glob
import json
import os
import re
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
                found = epoch_seconds(event["epoch"])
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


HEADERLESS_SAMPLES = ["epoch", "duckdb_cdc_applied", "duckdb_cdc_backlog_records"]


def read_samples(path):
    with open(path, encoding="utf-8") as handle:
        lines = [line for line in handle.read().splitlines() if line.strip()]
    if not lines:
        return []
    if not any(ch.isalpha() for ch in lines[0]):
        lines.insert(0, ",".join(HEADERLESS_SAMPLES))
    rows = [{(k or "").lower(): v for k, v in row.items()} for row in csv.DictReader(lines)]
    for row in rows:
        if row.get("epoch"):
            row["epoch"] = epoch_seconds(row["epoch"])
    return rows


MILLISECOND_EPOCH = 1e11


def epoch_seconds(value):
    epoch = float(value)
    return epoch / 1000.0 if epoch > MILLISECOND_EPOCH else epoch


def sampler_dirs(directory):
    found = []
    if not directory or not os.path.isdir(directory):
        return found
    for root, _dirs, files in os.walk(directory):
        if "samples.csv" in files and "meta.json" not in files:
            found.append(root)
    return sorted(found)


SAMPLED_SCENARIOS = ("live", "drain", "steady", "paced")


def expects_samples(run_dir):
    if os.path.exists(os.path.join(run_dir, "samples.csv")):
        return True
    try:
        with open(os.path.join(run_dir, "meta.json"), encoding="utf-8") as handle:
            meta = json.load(handle)
    except (OSError, ValueError):
        return True
    harness = str(meta.get("bench_harness") or "")
    if harness:
        return harness.endswith("run_cdc_apply.sh")
    return meta.get("scenario") in SAMPLED_SCENARIOS


def pauses(run_dir, threshold):
    path = os.path.join(run_dir, "samples.csv")
    if not os.path.exists(path):
        return None
    rows = read_samples(path)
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


FLAGS = {"ON": "ON", "TRUE": "ON", "1": "ON", "OFF": "OFF", "FALSE": "OFF", "0": "OFF"}
SIZE_UNITS = {"K": 1, "M": 2, "G": 3, "T": 4}


def normal_value(value):
    text = str(value if value is not None else "").strip().upper()
    if len(text) > 1 and text[-1] in SIZE_UNITS and text[:-1].isdigit():
        return str(int(text[:-1]) * 1024 ** SIZE_UNITS[text[-1]])
    return text


def same_value(wanted, actual):
    wanted, actual = normal_value(wanted), normal_value(actual)
    if wanted in FLAGS and actual in FLAGS:
        return FLAGS[wanted] == FLAGS[actual]
    return wanted == actual


def result_files(directory, pattern):
    found = []
    if not directory or not os.path.isdir(directory):
        return found
    for root, _dirs, files in os.walk(directory):
        found.extend(os.path.join(root, name) for name in files if fnmatch.fnmatch(name, pattern))
    return sorted(found)


RUN_FIELDS = ("records", "secs", "durable_secs", "samples", "max_poll_gap_s", "longest_no_progress_s",
              "start_ts", "end_ts", "durable_end_ts", "windows")
WINDOW_FIELDS = ("start_ts", "end_ts", "cpu_steal_pct", "cpu_busy_pct", "disk_util_pct")


CANARY_WAL_BYTES = 1 << 20

CEILING_REASON = re.compile(r"rate \d+ tx/s is above what the source delivers: sysbench stopped with "
                            r"'The event queue is full' \(ceiling\), see [^;]*")
NOT_FLAT_REASON = "the backlog grew during the steady window"


def other_failures(meta, ceiling_hit, not_flat):
    text = str(meta.get("partial_reasons") or "")
    if ceiling_hit:
        text = CEILING_REASON.sub("", text)
    if not_flat:
        text = text.replace(NOT_FLAT_REASON, "")
    return [part.strip() for part in text.split(";") if part.strip()]


def check_run_json(path, name, threshold, reasons, canary=False):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        reasons.append("%s is not readable JSON (%s): the step left no result" % (name, exc))
        return None
    if not isinstance(data, dict):
        reasons.append("%s is not a JSON object: the step left no result" % name)
        return None
    if "error" in data:
        reasons.append("%s reports an error: %s" % (name, data["error"]))
        return None
    if not os.path.basename(path).startswith("run_"):
        return None
    missing = [field for field in RUN_FIELDS if field not in data]
    windows = data.get("windows") if isinstance(data.get("windows"), dict) else {}
    for window in ("applied", "durable"):
        if not isinstance(windows.get(window), dict) or any(field not in windows[window] for field in WINDOW_FIELDS):
            missing.append("windows.%s" % window)
    if missing:
        reasons.append("%s lacks %s: the measurement cannot be checked" % (name, ", ".join(missing)))
        return None
    if not data["samples"]:
        reasons.append("%s has no progress samples: pause analysis is missing" % name)
    if data["max_poll_gap_s"] > 5:
        reasons.append("poll gap %.1f s in %s: pause analysis is unreliable" % (data["max_poll_gap_s"], name))
    requested = data.get("requested") or {}
    settings = data.get("settings") or {}
    if requested and not isinstance(settings, dict):
        settings = {}
    wrong = ["%s=%s (requested %s)" % (key, settings.get(key), value)
             for key, value in sorted(requested.items()) if not same_value(value, settings.get(key))]
    if wrong:
        reasons.append("%s ran with settings that differ from the request: %s" % (name, ", ".join(wrong)))
    if canary:
        idle = sorted(short for short, info in (data.get("switches") or {}).items()
                      if isinstance(info, dict) and same_value("ON", info.get("requested")) and not info.get("runs"))
        if idle:
            reasons.append("%s: switches requested ON never ran (%s): their measurement would compare nothing" % (name, ", ".join(idle)))
        wal = data.get("wal_bytes_after_checkpoint")
        if wal is None or wal > CANARY_WAL_BYTES:
            reasons.append("%s: %s WAL bytes remain after FORCE CHECKPOINT: the durable window misses part of the write" % (name, wal))
    longest = float(data["longest_no_progress_s"])
    stalls = [{"start": data["start_ts"], "seconds": longest}] if longest > threshold else []
    return {
        "pauses": {"run": name, "samples": data["samples"], "max_sample_gap_s": data["max_poll_gap_s"],
                   "stalls": stalls, "stall_count": len(stalls), "stall_max_s": longest if stalls else 0.0},
        "windows": {window: windows[window] for window in ("applied", "durable")},
    }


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
    ap.add_argument("--canary", type=int, default=0)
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
        ceiling_hit = str(meta.get("ceiling_hit", "")) == "1"
        flat_lost = str(meta.get("steady_flat", "")) == "0"
        if ceiling_hit:
            ceiling = True
            notes.append("%s: the requested rate is above what the source delivers (sysbench stopped, ceiling)" % name)
        elif flat_lost:
            not_flat = True
            notes.append("%s: the backlog did not stay flat at the set rate: the rate does not hold" % name)
        status = meta.get("status")
        if status == "partial" and (ceiling_hit or flat_lost):
            others = other_failures(meta, ceiling_hit, flat_lost)
            if others:
                reasons.append("harness status of %s is partial for more than the %s: %s"
                               % (name, "ceiling" if ceiling_hit else "backlog growth", "; ".join(others)))
        elif status != "ok":
            reasons.append("harness status of %s is %s" % (name, status))
    if args.require_runs and len(runs) < args.require_runs:
        reasons.append("%d harness run(s) found in %s, %d expected: the step left no result" % (len(runs), args.dir, args.require_runs))
    if args.require_files and not has_files(args.dir, args.require_files):
        reasons.append("no result file matching %s in %s: the step left no result" % (args.require_files, args.dir))
    patterns = ["run_*.json"]
    if args.require_files.endswith(".json") and args.require_files not in patterns:
        patterns.append(args.require_files)
    checked = sorted({path for pattern in patterns for path in result_files(args.dir, pattern)})
    measured = []
    for path in checked:
        info = check_run_json(path, os.path.relpath(path, os.path.dirname(args.dir)), args.pause_threshold, reasons, bool(args.canary))
        if info:
            measured.append(info)
    windowed = bool(measured)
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

        step_only = " over the whole step, not gated: the runs are gated on their own measurement windows"
        for role, stats in per_role("cpu_steal_pct").items():
            if stats["p95"] > args.max_steal:
                text = "steal on %s: p95 %.2f%% > %.1f%%" % (role, stats["p95"], args.max_steal)
                (notes if windowed else reasons).append(text + (step_only if windowed else ""))
        client = per_role("cpu_busy_pct").get("client")
        if client and client["p95"] > args.max_client_cpu:
            text = "load generator saturated: client cpu p95 %.0f%% > %.0f%%" % (client["p95"], args.max_client_cpu)
            (notes if windowed else reasons).append(text + (step_only if windowed else ""))
        for role, stats in per_role("disk_util_pct").items():
            if role in ("source", "replica") and stats["p50"] > args.io_util:
                text = "%s disk util p50 %.0f%%: io bound, do not attribute the limit to the engine" % (role, stats["p50"])
                notes.append(text + (step_only if windowed else ""))
        if args.window_sec:
            for node, stats in metrics.get("cpu_busy_pct", {}).items():
                if stats["samples"] < args.min_coverage * args.window_sec:
                    reasons.append("metrics gap on %s: %d samples for a %.0f s window" % (roles.get(node, node), stats["samples"], args.window_sec))
        if args.require_metrics:
            for node, role in sorted(roles.items()):
                if node not in metrics.get("cpu_busy_pct", {}):
                    reasons.append("no metrics for %s (%s): the report has no cpu_busy_pct row for this node, so it was not sampled in the window" % (role, node))
        for metric in ("cdc_spool_gib", "duckdb_db_gib", "duckdb_wal_gib", "mariadbd_rss_gib"):
            for role, stats in per_role(metric).items():
                notes.append("%s %s max %.2f" % (role, metric, stats["max"]))

    for info in measured:
        run = info["pauses"]["run"]
        for window, stats in info["windows"].items():
            if stats["cpu_steal_pct"] > args.max_steal:
                reasons.append("steal on the replica in the %s window of %s: mean %.2f%% > %.1f%%" % (window, run, stats["cpu_steal_pct"], args.max_steal))
            if stats["disk_util_pct"] > args.io_util:
                notes.append("replica disk util in the %s window of %s: mean %.0f%%: io bound, do not attribute the limit to the engine" % (window, run, stats["disk_util_pct"]))

    pause_info = [info["pauses"] for info in measured]
    missing = []
    for run_dir in runs + [d for d in sampler_dirs(args.dir) if d not in runs]:
        name = os.path.relpath(run_dir, os.path.dirname(args.dir))
        info = pauses(run_dir, args.pause_threshold)
        if info is None and not expects_samples(run_dir):
            continue
        if info is None:
            missing.append("no readable samples.csv in %s: pauses cannot be checked" % name)
            continue
        if info.get("max_sample_gap_s", 0) > 5:
            reasons.append("sampler gap %.1f s in %s: pause analysis is unreliable" % (info["max_sample_gap_s"], name))
        pause_info.append({"run": name, **info})
    if ceiling:
        verdict = "ceiling"
    if not_flat and not ceiling:
        verdict = "not_flat"
    if verdict == "valid":
        reasons.extend(missing)
    else:
        notes.extend(missing)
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
