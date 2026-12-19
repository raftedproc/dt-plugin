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


def collect(dirs):
    chosen, superseded = {}, []
    for base in dirs:
        for path in glob.glob(os.path.join(base, "**", "spill_*.json"), recursive=True):
            m = NAME.match(os.path.basename(path))
            if not m:
                continue
            attempt = ATTEMPT.search(os.path.basename(os.path.dirname(path)))
            rank = (int(attempt.group(1)) if attempt else 0, os.path.getmtime(path))
            key = (m.group(1), int(m.group(2)), int(m.group(3)))
            if key in chosen:
                if chosen[key][0] >= rank:
                    superseded.append(path)
                    continue
                superseded.append(chosen[key][1])
            chosen[key] = (rank, path)
    runs = []
    for _key, (_rank, path) in sorted(chosen.items()):
        data = json.load(open(path, encoding="utf-8"))
        data["_path"] = path
        runs.append(data)
    runs.sort(key=lambda d: (d.get("order", 0), d.get("variant", "")))
    return runs, superseded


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


COLUMNS = [
    ("order", "order", 0), ("label", "run", 0), ("variant", "variant", 0), ("cdc_error", "CDC error", 0), ("stall", "stall", 0),
    ("longest_still_s", "longest still s", 0), ("data_age_mean_s", "age mean s", 1), ("data_age_max_s", "age max s", 0),
    ("peak_tmp_gib", "peak tmp GiB", 1), ("applied_tps", "applied tx/s", 0), ("tpmc", "tpmC", 0),
    ("queries", "queries", 0), ("query_errors", "query errors", 0), ("query_errors_max_temp", "of them max_temp", 0),
    ("gdb_in_window", "gdb in window", 0), ("catchup_s", "catch-up s", 0),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dirs", nargs="+")
    ap.add_argument("--out", default="")
    args = ap.parse_args()
    runs, superseded = collect(args.dirs)
    lines = ["| " + " | ".join(c[1] for c in COLUMNS) + " | note |", "|" + "---|" * (len(COLUMNS) + 1)]
    for r in runs:
        cells = [fmt(r.get(k), d) if isinstance(r.get(k), float) else fmt(r.get(k)) for k, _h, d in COLUMNS]
        lines.append("| " + " | ".join(cells) + " | " + (r.get("error") or "") + " |")
    variants = {}
    for v in ("A", "B"):
        ok = [r for r in runs if r.get("variant") == v and not r.get("error")]
        clean = [r for r in ok if not r.get("cdc_error")]
        variants[v] = {
            "runs": len(ok),
            "stalls": sum(1 for r in ok if r.get("stall")),
            "cdc_errors": sum(1 for r in ok if r.get("cdc_error")),
            "stall_or_cdc_error": sum(1 for r in ok if r.get("stall") or r.get("cdc_error")),
            "clean_runs": sum(1 for r in ok if not r.get("cdc_error")),
            "clean_stalls": sum(1 for r in ok if r.get("stall") and not r.get("cdc_error")),
            "excluded": sum(1 for r in runs if r.get("variant") == v and r.get("error")),
            "longest_still_s_median": median([r.get("longest_still_s") for r in clean]),
            "longest_still_s_max": max([r.get("longest_still_s") or 0 for r in clean], default=None),
            "data_age_mean_s_median": median([r.get("data_age_mean_s") for r in clean]),
            "data_age_max_s_max": max([r.get("data_age_max_s") or 0 for r in clean], default=None),
            "peak_tmp_gib_median": median([r.get("peak_tmp_gib") for r in clean]),
            "peak_tmp_gib_max": max([r.get("peak_tmp_gib") or 0 for r in clean], default=None),
            "applied_tps_median": median([r.get("applied_tps") for r in clean]),
            "tpmc_median": median([r.get("tpmc") for r in ok]),
            "queries": sum(r.get("queries") or 0 for r in ok),
            "query_errors": sum(r.get("query_errors") or 0 for r in ok),
            "query_errors_max_temp": sum(r.get("query_errors_max_temp") or 0 for r in ok),
        }
    a, b = variants["A"], variants["B"]
    p = fisher_greater(a["stall_or_cdc_error"], a["runs"], b["stall_or_cdc_error"], b["runs"]) if a["runs"] and b["runs"] else None
    p_stall = fisher_greater(a["clean_stalls"], a["clean_runs"], b["clean_stalls"], b["clean_runs"]) if a["clean_runs"] and b["clean_runs"] else None
    lines.append("")
    lines.append("| variant | runs | CDC errors | stalls | excluded | longest still s, median / max (runs without a CDC error) | age mean s, median (same) | age max s, max (same) | peak tmp GiB, median / max (same) | applied tx/s, median (same) | tpmC, median | queries | query errors | of them max_temp |")
    lines.append("|" + "---|" * 14)
    for v, label in (("A", "A: no cap"), ("B", "B: cap")):
        s = variants[v]
        lines.append("| %s | %d | %d | %d | %d | %s / %s | %s | %s | %s / %s | %s | %s | %d | %d | %d |" % (
            label, s["runs"], s["cdc_errors"], s["stalls"], s["excluded"], fmt(s["longest_still_s_median"]), fmt(s["longest_still_s_max"]),
            fmt(s["data_age_mean_s_median"]), fmt(s["data_age_max_s_max"]), fmt(s["peak_tmp_gib_median"]), fmt(s["peak_tmp_gib_max"]),
            fmt(s["applied_tps_median"], 0), fmt(s["tpmc_median"], 0), s["queries"], s["query_errors"], s["query_errors_max_temp"]))
    lines.append("")
    threshold = fmt(runs[0].get("stall_threshold_s"), 0) if runs else "60"
    if p is None:
        lines.append("Fisher exact test: not computed, a variant has no usable run.")
    else:
        lines.append("Replication stopped (a stall: applied counter still >= %s s in the window, or the CDC applier in ERROR): A %d of %d, B %d of %d; one-sided Fisher exact test that A stops more often than B: p = %.4f."
                     % (threshold, a["stall_or_cdc_error"], a["runs"], b["stall_or_cdc_error"], b["runs"], p))
    if p_stall is not None:
        lines.append("Stalls only, runs without a CDC error: A %d of %d, B %d of %d; one-sided Fisher exact test: p = %.4f."
                     % (a["clean_stalls"], a["clean_runs"], b["clean_stalls"], b["clean_runs"], p_stall))
    if superseded:
        lines.append("Superseded by a later attempt: %s" % ", ".join(sorted(superseded)))
    text = "\n".join(lines) + "\n"
    sys.stdout.write(text)
    if args.out:
        os.makedirs(args.out, exist_ok=True)
        open(os.path.join(args.out, "summary.md"), "w", encoding="utf-8").write(text)
        summary = {"variants": variants, "fisher_one_sided_p": p, "fisher_one_sided_p_stalls_only": p_stall,
                   "runs": [dict({k: r.get(k) for k, _h, _d in COLUMNS}, error=r.get("error"), file=r["_path"]) for r in runs],
                   "superseded": sorted(superseded)}
        with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as handle:
            json.dump(summary, handle, indent=2, sort_keys=True)
            handle.write("\n")
    return 0 if runs else 1


if __name__ == "__main__":
    sys.exit(main())
