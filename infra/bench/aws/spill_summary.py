#!/usr/bin/env python3
import argparse
import glob
import json
import math
import os
import re
import statistics
import sys

NAME = re.compile(r"^spill_([AB])_b(\d+)_r(\d+)\.json$")
ATTEMPT = re.compile(r"-a(\d+)$")


def fisher_greater(a_hit, a_n, b_hit, b_n):
    total, hits = a_n + b_n, a_hit + b_hit
    denom = math.comb(total, a_n)
    p = 0.0
    for x in range(a_hit, min(hits, a_n) + 1):
        p += math.comb(hits, x) * math.comb(total - hits, a_n - x) / denom
    return min(1.0, p)


def collect(dirs, stand_id):
    chosen, superseded, foreign = {}, [], []
    for base in dirs:
        for path in glob.glob(os.path.join(base, "**", "spill_*.json"), recursive=True):
            m = NAME.match(os.path.basename(path))
            if not m:
                continue
            data = json.load(open(path, encoding="utf-8"))
            if stand_id and data.get("stand_id") != stand_id:
                foreign.append(path)
                continue
            attempt = ATTEMPT.search(os.path.basename(os.path.dirname(path)))
            rank = (int(attempt.group(1)) if attempt else 0, os.path.getmtime(path))
            key = (m.group(1), int(m.group(2)), int(m.group(3)))
            if key in chosen:
                if chosen[key][0] >= rank:
                    superseded.append(path)
                    continue
                superseded.append(chosen[key][2]["_path"])
            data["_path"] = path
            chosen[key] = (rank, path, data)
    runs = [entry[2] for _key, entry in sorted(chosen.items())]
    runs.sort(key=lambda d: (d.get("order", 0), d.get("variant", "")))
    return runs, superseded, foreign


def fmt(value, digits=1):
    if value is None:
        return "-"
    if isinstance(value, bool):
        return "yes" if value else "no"
    if isinstance(value, float):
        return ("%%.%df" % digits) % value
    return str(value)


def median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def top(values):
    values = [v for v in values if v is not None]
    return max(values) if values else None


COLUMNS = [
    ("order", "order", 0), ("label", "run", 0), ("variant", "variant", 0), ("stopped", "stopped", 0),
    ("stall", "stall", 0), ("longest_still_s", "longest still s", 0), ("longest_still_raw_s", "raw, with gdb pauses", 0),
    ("cdc_error_phase", "CDC error", 0), ("catchup_timeout_phase", "catch-up timeout", 0), ("catchup_outcome", "catch-up outcome", 0), ("driver_problem", "driver", 0),
    ("data_age_mean_s", "age mean s", 1), ("data_age_max_s", "age max s", 0), ("tmp_kb_at_window_start", "tmp KiB at start", 0),
    ("peak_tmp_gib", "peak tmp GiB", 1), ("cap_effective_bytes", "cap seen B", 0), ("applied_tps", "applied tx/s", 0),
    ("tpmc", "tpmC", 0), ("queries", "queries", 0), ("query_errors", "query errors", 0),
    ("query_errors_max_temp", "of them cap", 0), ("gdb_in_window", "gdb in window", 0), ("catchup_s", "catch-up s", 0),
]


def cell(run, key, digits):
    value = run.get(key)
    if value == "":
        return "-"
    if isinstance(value, float):
        return fmt(value, digits)
    return fmt(value)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dirs", nargs="+")
    ap.add_argument("--out", default="")
    ap.add_argument("--stand-id", default="")
    args = ap.parse_args()
    runs, superseded, foreign = collect(args.dirs, args.stand_id)
    lines = ["| " + " | ".join(c[1] for c in COLUMNS) + " | note |", "|" + "---|" * (len(COLUMNS) + 1)]
    for r in runs:
        lines.append("| " + " | ".join(cell(r, k, d) for k, _h, d in COLUMNS) + " | " + (r.get("error") or "") + " |")

    variants = {}
    blocks = {}
    for v in ("A", "B"):
        mine = [r for r in runs if r.get("variant") == v]
        ok = [r for r in mine if not r.get("error") and r.get("measured")]
        clean = [r for r in ok if not r.get("cdc_error_in_window") and r.get("catchup_outcome") != "stalled"]
        for r in ok:
            blocks.setdefault((v, r.get("block")), []).append(bool(r.get("stopped")))
        variants[v] = {
            "runs": len(ok),
            "stopped": sum(1 for r in ok if r.get("stopped")),
            "stalls": sum(1 for r in ok if r.get("stall")),
            "stalls_raw": sum(1 for r in ok if r.get("stall_raw")),
            "cdc_errors_in_window": sum(1 for r in ok if r.get("cdc_error_in_window")),
            "cdc_errors_warmup": sum(1 for r in mine if r.get("cdc_error_phase") == "warmup"),
            "cdc_errors_after_window": sum(1 for r in mine if r.get("cdc_error_phase") == "after_window"),
            "catchup_timeouts": sum(1 for r in ok if r.get("catchup_outcome") == "stalled"),
            "catchup_slow": sum(1 for r in ok if r.get("catchup_outcome") == "slow"),
            "catchup_timeouts_warmup": sum(1 for r in mine if r.get("catchup_timeout_phase") == "warmup"),
            "driver_problems": sum(1 for r in mine if r.get("driver_problem")),
            "not_measured": sum(1 for r in mine if not r.get("error") and not r.get("measured")),
            "excluded": sum(1 for r in mine if r.get("error")),
            "clean_runs": len(clean),
            "clean_stalls": sum(1 for r in clean if r.get("stall")),
            "longest_still_s_median": median([r.get("longest_still_s") for r in clean]),
            "longest_still_s_max": top([r.get("longest_still_s") for r in clean]),
            "data_age_mean_s_median": median([r.get("data_age_mean_s") for r in clean]),
            "data_age_max_s_max": top([r.get("data_age_max_s") for r in clean]),
            "peak_tmp_gib_median": median([r.get("peak_tmp_gib") for r in clean]),
            "peak_tmp_gib_max": top([r.get("peak_tmp_gib") for r in clean]),
            "applied_tps_median": median([r.get("applied_tps") for r in clean]),
            "tpmc_median": median([r.get("tpmc") for r in ok]),
            "queries": sum(r.get("queries") or 0 for r in ok),
            "query_errors": sum(r.get("query_errors") or 0 for r in ok),
            "query_errors_max_temp": sum(r.get("query_errors_max_temp") or 0 for r in ok),
            "cap_effective_bytes": top([r.get("cap_effective_bytes") for r in mine]),
            "blocks": 0,
            "blocks_stopped": 0,
        }
    for (v, _b), outcomes in blocks.items():
        variants[v]["blocks"] += 1
        variants[v]["blocks_stopped"] += 1 if any(outcomes) else 0

    a, b = variants["A"], variants["B"]

    def test(hit, n):
        return fisher_greater(a[hit], a[n], b[hit], b[n]) if a[n] and b[n] else None

    p = test("stopped", "runs")
    p_raw = test("stalls_raw", "runs")
    p_stall = test("clean_stalls", "clean_runs")
    p_block = test("blocks_stopped", "blocks")

    lines.append("")
    head = ["variant", "runs", "stopped", "stalls", "stalls raw", "CDC errors in window / warmup / after",
            "catch-up timeouts after window stalled / slow / warmup", "driver problems", "not measured", "excluded",
            "longest still s, median / max (runs without CDC error or stalled catch-up)", "age mean s, median (same)",
            "age max s, max (same)", "peak tmp GiB, median / max (same)", "applied tx/s, median (same)",
            "tpmC, median", "queries", "query errors", "of them cap", "cap seen B", "blocks stopped"]
    lines.append("| " + " | ".join(head) + " |")
    lines.append("|" + "---|" * len(head))
    for v, label in (("A", "A: no cap"), ("B", "B: cap")):
        x = variants[v]
        lines.append("| " + " | ".join([
            label, str(x["runs"]), str(x["stopped"]), str(x["stalls"]), str(x["stalls_raw"]),
            "%d / %d / %d" % (x["cdc_errors_in_window"], x["cdc_errors_warmup"], x["cdc_errors_after_window"]),
            "%d / %d / %d" % (x["catchup_timeouts"], x["catchup_slow"], x["catchup_timeouts_warmup"]), str(x["driver_problems"]),
            str(x["not_measured"]), str(x["excluded"]),
            "%s / %s" % (fmt(x["longest_still_s_median"]), fmt(x["longest_still_s_max"])),
            fmt(x["data_age_mean_s_median"]), fmt(x["data_age_max_s_max"]),
            "%s / %s" % (fmt(x["peak_tmp_gib_median"]), fmt(x["peak_tmp_gib_max"])),
            fmt(x["applied_tps_median"], 0), fmt(x["tpmc_median"], 0), str(x["queries"]), str(x["query_errors"]),
            str(x["query_errors_max_temp"]), fmt(x["cap_effective_bytes"], 0),
            "%d of %d" % (x["blocks_stopped"], x["blocks"])]) + " |")
    lines.append("")
    threshold = fmt(runs[0].get("stall_threshold_s"), 0) if runs else "60"
    if p is None:
        lines.append("Fisher exact test: not computed, a variant has no measured run.")
    else:
        lines.append("Replication stopped in the window (applied counter still >= %s s outside gdb pauses, a CDC error in the window, or a catch-up after it that timed out while stalled): A %d of %d, B %d of %d; one-sided Fisher exact test that A stops more often than B: p = %.4f."
                     % (threshold, a["stopped"], a["runs"], b["stopped"], b["runs"], p))
    if p_block is not None:
        lines.append("Blocks with at least one stopped run: A %d of %d, B %d of %d; one-sided Fisher exact test: p = %.4f."
                     % (a["blocks_stopped"], a["blocks"], b["blocks_stopped"], b["blocks"], p_block))
    if p_stall is not None:
        lines.append("Stalls only, runs without a CDC error in the window or a stalled catch-up: A %d of %d, B %d of %d; one-sided Fisher exact test: p = %.4f."
                     % (a["clean_stalls"], a["clean_runs"], b["clean_stalls"], b["clean_runs"], p_stall))
    if p_raw is not None:
        lines.append("Stalls with gdb pauses counted as still time: A %d of %d, B %d of %d; one-sided Fisher exact test: p = %.4f."
                     % (a["stalls_raw"], a["runs"], b["stalls_raw"], b["runs"], p_raw))
    if args.stand_id:
        lines.append("Runs of stand %s only; %d JSON files of other stands ignored." % (args.stand_id, len(foreign)))
    if superseded:
        lines.append("Superseded by a later attempt: %s" % ", ".join(sorted(superseded)))
    text = "\n".join(lines) + "\n"
    sys.stdout.write(text)
    if args.out:
        os.makedirs(args.out, exist_ok=True)
        open(os.path.join(args.out, "summary.md"), "w", encoding="utf-8").write(text)
        summary = {"stand_id": args.stand_id, "variants": variants, "fisher_one_sided_p": p,
                   "fisher_one_sided_p_blocks": p_block, "fisher_one_sided_p_stalls_only": p_stall,
                   "fisher_one_sided_p_stalls_raw": p_raw,
                   "runs": [dict({k: r.get(k) for k, _h, _d in COLUMNS}, error=r.get("error"), measured=r.get("measured"),
                                 block=r.get("block"), file=r["_path"]) for r in runs],
                   "superseded": sorted(superseded), "ignored_other_stands": sorted(foreign)}
        with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as handle:
            json.dump(summary, handle, indent=2, sort_keys=True)
            handle.write("\n")
    return 0 if runs else 1


if __name__ == "__main__":
    sys.exit(main())
