#!/usr/bin/env python3
"""Aggregate bench/branching runs into one "size x filesystem x metric" table.

Input: one or more directories (searched recursively for metrics.csv) or CSV
files written by measure.py / the branching scripts. Long-format rows are
grouped by (filesystem, size, phase, metric); every run contributes one value
(the median of its rows for that metric), and the group is reported as
median [p25-p75], IQR, min..max and the number of runs.

Besides the raw metrics a few ratios are derived per run, because they are what
the comparison is actually about (formulas are printed in the summary):

  write_slowdown_pct           100 * (baseline tps - branch tps) / baseline tps
  branch_overhead_ms           branch_cmd_ms - snapshot_cmd_ms
  branch_ms_per_data_gib       branch_cmd_ms / data GiB
  snapshot_ms_per_data_gib     snapshot_cmd_ms / data GiB
  space_branch_exclusive_pct   100 * branch exclusive bytes / main bytes
  snapshot_downtime_pct        100 * snapshot_downtime_ms / snapshot_cmd_ms

Output: summary.md, summary.csv and summary.json next to the inputs (or in
--out). The markdown table is also printed, so "summarize.py <dir>" is enough
to read the result.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import sys
from collections import OrderedDict
from datetime import datetime, timezone
from pathlib import Path

VERSION = "0.1.0"
HEADER = ["timestamp", "label", "run", "phase", "metric",
          "value", "unit", "fs", "size_gib", "note"]

PHASE_ORDER = [
    "baseline", "backup-stage", "lab", "fill", "before-fill", "after-fill",
    "after-baseline", "snapshot", "after-snapshot", "branch", "after-branch",
    "startup", "write", "after-write", "derived", "ts",
]

# Ratios that are read directly from two other rows of the same run.
DERIVED = [
    ("write_slowdown_pct", "pct",
     "100 * (baseline tps - branch tps) / baseline tps"),
    ("branch_overhead_ms", "ms", "branch_cmd_ms - snapshot_cmd_ms"),
    ("branch_ms_per_data_gib", "ms/GiB", "branch_cmd_ms / data GiB"),
    ("snapshot_ms_per_data_gib", "ms/GiB", "snapshot_cmd_ms / data GiB"),
    ("space_branch_exclusive_pct", "pct",
     "100 * branch exclusive bytes / main bytes"),
    ("snapshot_downtime_pct", "pct",
     "100 * snapshot_downtime_ms / snapshot_cmd_ms"),
]


def die(message: str, code: int = 1) -> "None":
    print("summarize.py: " + message, file=sys.stderr)
    raise SystemExit(code)


def warn(message: str) -> None:
    print("summarize.py: warning: " + message, file=sys.stderr)


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def percentile(values, q: float):
    if not values:
        return None
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    position = (len(ordered) - 1) * q
    low = int(math.floor(position))
    high = min(low + 1, len(ordered) - 1)
    fraction = position - low
    return ordered[low] + (ordered[high] - ordered[low]) * fraction


def median(values):
    if not values:
        return None
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[middle]
    return (ordered[middle - 1] + ordered[middle]) / 2.0


def to_float(text: str):
    if text is None:
        return None
    token = str(text).strip()
    if not token:
        return None
    try:
        value = float(token)
    except ValueError:
        return None
    if not math.isfinite(value):
        return None
    return value


def discover(inputs) -> "list[Path]":
    files: "list[Path]" = []
    for item in inputs:
        path = Path(item)
        if path.is_file():
            files.append(path)
            continue
        if not path.exists():
            die("no such path: " + str(path), 2)
        for candidate in sorted(path.rglob("metrics.csv")):
            files.append(candidate)
    unique = []
    seen = set()
    for path in files:
        key = str(path.resolve())
        if key in seen:
            continue
        seen.add(key)
        unique.append(path)
    return unique


def read_rows(files) -> "list[dict]":
    rows: "list[dict]" = []
    for path in files:
        try:
            with open(path, encoding="utf-8", newline="") as handle:
                reader = csv.reader(handle)
                try:
                    header = next(reader)
                except StopIteration:
                    warn("empty file: " + str(path))
                    continue
                if header != HEADER:
                    warn("unexpected header in {}: {}".format(path, header))
                    continue
                for record in reader:
                    if len(record) != len(HEADER):
                        continue
                    row = dict(zip(HEADER, record))
                    value = to_float(row["value"])
                    if value is None:
                        continue
                    row["value"] = value
                    row["run"] = int(to_float(row["run"]) or 0)
                    row["size_gib"] = to_float(row["size_gib"]) or 0.0
                    rows.append(row)
        except OSError as error:
            warn("cannot read {}: {}".format(path, error))
    return rows


def group_rows(rows, split_labels: bool) -> "OrderedDict":
    groups: "OrderedDict[tuple, dict]" = OrderedDict()
    for row in rows:
        key = (row["fs"], row["size_gib"], row["phase"], row["metric"])
        if split_labels:
            key = (row["label"],) + key
        entry = groups.setdefault(key, {"values": {}, "labels": set(), "unit": row["unit"],
                                        "notes": set()})
        entry["values"].setdefault(row["run"], []).append(row["value"])
        entry["labels"].add(row["label"])
        if row["note"]:
            entry["notes"].add(row["note"])
    return groups


def per_run_medians(entry) -> "dict":
    return {run: median(values) for run, values in entry["values"].items()}


def stats(values) -> dict:
    ordered = sorted(values)
    med = median(ordered)
    p25 = percentile(ordered, 0.25)
    p75 = percentile(ordered, 0.75)
    return {
        "runs": len(ordered),
        "median": med,
        "p25": p25,
        "p75": p75,
        "iqr": (p75 - p25) if (p25 is not None and p75 is not None) else None,
        "min": ordered[0] if ordered else None,
        "max": ordered[-1] if ordered else None,
    }


def table_for(group_map, split_labels: bool) -> "tuple[list, list]":
    """Return (columns, rows) where rows carry per-column stats."""
    columns = []
    seen = set()
    for key in group_map:
        if split_labels:
            label, fs, size, phase, metric = key
            column = (fs, size, label)
        else:
            fs, size, phase, metric = key
            column = (fs, size, "")
        if column in seen:
            continue
        seen.add(column)
        columns.append(column)
    columns.sort(key=lambda item: (item[1], item[0], item[2]))

    metric_keys = []
    seen_metrics = set()
    for key in group_map:
        if split_labels:
            label, fs, size, phase, metric = key
        else:
            fs, size, phase, metric = key
        metric_key = (phase, metric)
        if metric_key in seen_metrics:
            continue
        seen_metrics.add(metric_key)
        metric_keys.append(metric_key)
    metric_keys.sort(key=lambda item: (PHASE_ORDER.index(item[0])
                                        if item[0] in PHASE_ORDER else len(PHASE_ORDER),
                                        item[0], item[1]))

    table_rows = []
    for phase, metric in metric_keys:
        cells = []
        units = set()
        for fs, size, label in columns:
            if split_labels:
                entry = group_map.get((label, fs, size, phase, metric))
            else:
                entry = group_map.get((fs, size, phase, metric))
            if not entry:
                cells.append(None)
                continue
            values = per_run_medians(entry)
            cells.append({"stats": stats(list(values.values())),
                          "labels": sorted(entry["labels"]),
                          "notes": sorted(entry["notes"])})
            units.add(entry["unit"])
        table_rows.append({"phase": phase, "metric": metric,
                           "units": sorted(units), "cells": cells})
    return columns, table_rows


def display(value, unit: str):
    """Convert a value into a readable unit for the markdown table."""
    if value is None:
        return None, unit
    if unit == "bytes":
        return value / float(1024 ** 3), "GiB"
    return value, unit


def fmt(value, unit: str = "") -> str:
    if value is None:
        return "-"
    shown, unit = display(value, unit)
    if shown is None:
        return "-"
    magnitude = abs(shown)
    if magnitude >= 1000:
        text = "{:.0f}".format(shown)
    elif magnitude >= 100:
        text = "{:.1f}".format(shown)
    elif magnitude >= 1:
        text = "{:.2f}".format(shown)
    elif magnitude == 0:
        text = "0"
    else:
        text = "{:.4f}".format(shown)
    return text.strip()


def cell_text(cell, unit: str = "") -> str:
    if cell is None:
        return "-"
    entry = cell["stats"]
    if entry["median"] is None:
        return "-"
    text = fmt(entry["median"], unit)
    if entry["p25"] is not None and entry["p75"] is not None and entry["runs"] > 1:
        text += " [{}-{}]".format(fmt(entry["p25"], unit), fmt(entry["p75"], unit))
    return text


def derived_values(rows) -> "list[dict]":
    """Compute the ratio metrics per (label, fs, size, run)."""
    index = {}
    labels = {}
    for row in rows:
        key = (row["label"], row["fs"], row["size_gib"], row["run"], row["phase"], row["metric"])
        index[key] = row["value"]
        labels[(row["label"], row["fs"], row["size_gib"], row["run"])] = row
    out = []
    for (label, fs, size, run), sample in list(labels.items()):
        base_key = (label, fs, size, run)

        def get(phase, metric):
            return index.get((label, fs, size, run, phase, metric))

        def get_any(phase, metric):
            """Single-shot rows (fill size, baseline) are recorded once, run 0."""
            for candidate_run in (run, 0):
                value = index.get((label, fs, size, candidate_run, phase, metric))
                if value is not None:
                    return value
            for key, value in index.items():
                if key[0] == label and key[1] == fs and key[2] == size \
                        and key[4] == phase and key[5] == metric:
                    return value
            return None

        baseline = index.get((label, fs, size, 0, "baseline", "write_baseline_tps"))
        branch_tps = get("write", "write_branch_tps")
        branch_ms = get("branch", "branch_cmd_ms")
        snapshot_ms = get("snapshot", "snapshot_cmd_ms")
        snapshot_down = get("snapshot", "snapshot_downtime_ms")
        data_bytes = get_any("after-fill", "space_main_total_bytes") or get_any("fill", "fill_bytes_estimate")
        branch_bytes = get("after-branch", "space_branch_exclusive_bytes")
        data_gib = (data_bytes / float(1024 ** 3)) if data_bytes else None
        derived = []
        if baseline and branch_tps and baseline > 0:
            derived.append(("write_slowdown_pct",
                            100.0 * (baseline - branch_tps) / baseline, "pct"))
        if branch_ms is not None and snapshot_ms is not None:
            derived.append(("branch_overhead_ms", branch_ms - snapshot_ms, "ms"))
        if branch_ms is not None and data_gib:
            derived.append(("branch_ms_per_data_gib", branch_ms / data_gib, "ms/GiB"))
        if snapshot_ms is not None and data_gib:
            derived.append(("snapshot_ms_per_data_gib", snapshot_ms / data_gib, "ms/GiB"))
        if data_bytes and branch_bytes is not None:
            derived.append(("space_branch_exclusive_pct",
                            100.0 * branch_bytes / data_bytes, "pct"))
        if snapshot_ms and snapshot_down is not None:
            derived.append(("snapshot_downtime_pct",
                            100.0 * snapshot_down / snapshot_ms, "pct"))
        for metric, value, unit in derived:
            if value is None or not math.isfinite(value):
                continue
            out.append({"timestamp": utc_now(), "label": label, "run": run,
                        "phase": "derived", "metric": metric,
                        "value": value, "unit": unit, "fs": fs,
                        "size_gib": size, "note": "derived"})
    return out


def render_markdown(columns, table_rows, rows, files, split_labels, min_runs) -> str:
    lines = []
    labels = sorted({row["label"] for row in rows})
    names = sorted({str(Path(path).parent) for path in files})
    title = Path(names[0]).name if len(names) == 1 else "{} каталогов".format(len(names))
    lines.append("# branching: сводка — {}".format(title))
    lines.append("")
    lines.append("Прогонов в таблице: {} строк, {} файл(ов).".format(len(rows), len(files)))
    if labels:
        lines.append("")
        lines.append("Метки: " + ", ".join("`" + label + "`" for label in labels))
    lines.append("")
    header = ["фаза", "метрика", "ед."]
    for fs, size, label in columns:
        column = "{} {}G".format(fs, int(size) if float(size).is_integer() else size)
        if split_labels and label:
            column += " " + label
        header.append(column)
    lines.append("| " + " | ".join(header) + " |")
    lines.append("|" + "|".join(["---"] + ["---:"] * (len(header) - 1)) + "|")
    for row in table_rows:
        unit = row["units"][0] if len(row["units"]) == 1 else (row["units"][0] if row["units"] else "")
        display_unit = "GiB" if unit == "bytes" else unit
        cells = [cell_text(cell, unit) for cell in row["cells"]]
        lines.append("| {} | {} | {} | {} |".format(
            row["phase"], row["metric"], display_unit, " | ".join(cells)))
    lines.append("")
    lines.append("В ячейке: медиана по прогонам, в скобках p25-p75 (IQR как разность)."
                 " Метрики с числом прогонов < {} помечены в summary.csv.".format(min_runs))
    lines.append("")
    lines.append("## Производные метрики")
    lines.append("")
    lines.append("| метрика | формула |")
    lines.append("|---|---|")
    for metric, unit, formula in DERIVED:
        lines.append("| {} | {} |".format(metric, formula))
    lines.append("")
    missing = []
    for row in table_rows:
        for fs, size, label in columns:
            cell = row["cells"][columns.index((fs, size, label))]
            if cell is None:
                missing.append("{}/{}G {} {}".format(fs, int(size), row["phase"], row["metric"]))
    if missing:
        lines.append("## Пропуски")
        lines.append("")
        lines.append("Нет данных для: " + ", ".join(sorted(set(missing))[:40]))
        lines.append("")
    return "\n".join(lines)


def write_outputs(out_dir: Path, columns, table_rows, rows, files, split_labels,
                  min_runs) -> "Path":
    out_dir.mkdir(parents=True, exist_ok=True)
    markdown = render_markdown(columns, table_rows, rows, files, split_labels, min_runs)
    (out_dir / "summary.md").write_text(markdown + "\n", encoding="utf-8")

    csv_rows = []
    json_groups = []
    for row in table_rows:
        for index, (fs, size, label) in enumerate(columns):
            cell = row["cells"][index]
            if cell is None:
                continue
            entry = cell["stats"]
            unit = row["units"][0] if row["units"] else ""
            csv_rows.append({
                "fs": fs, "size_gib": size, "label": label,
                "phase": row["phase"], "metric": row["metric"], "unit": unit,
                "runs": entry["runs"], "median": entry["median"],
                "p25": entry["p25"], "p75": entry["p75"], "iqr": entry["iqr"],
                "min": entry["min"], "max": entry["max"],
                "notes": " | ".join(cell["notes"]),
            })
            json_groups.append({"fs": fs, "size_gib": size, "label": label,
                                "phase": row["phase"], "metric": row["metric"],
                                "unit": unit, **entry})
    with open(out_dir / "summary.csv", "w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, lineterminator="\n",
                                fieldnames=["fs", "size_gib", "label", "phase",
                                                    "metric", "unit", "runs", "median",
                                                    "p25", "p75", "iqr", "min", "max", "notes"])
        writer.writeheader()
        writer.writerows(csv_rows)

    payload = {
        "version": VERSION,
        "generated_at": utc_now(),
        "inputs": [str(path) for path in files],
        "labels": sorted({row["label"] for row in rows}),
        "split_labels": split_labels,
        "min_runs": min_runs,
        "groups": json_groups,
    }
    (out_dir / "summary.json").write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return out_dir / "summary.md"


def parse_args(argv=None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="summarize.py",
        description="Aggregate branching runs into a size x filesystem x metric table.",
        epilog="Example: summarize.py local/artifacts/branching",
    )
    parser.add_argument("inputs", nargs="+",
                        help="directories to search for metrics.csv, or CSV files")
    parser.add_argument("--out", help="output directory (default: the first input directory)")
    parser.add_argument("--split-labels", action="store_true",
                        help="add the label to the group key and the column header")
    parser.add_argument("--min-runs", type=int, default=2,
                        help="warn when a group has fewer runs (default 2)")
    parser.add_argument("--quiet", action="store_true", help="do not print the table")
    parser.add_argument("--version", action="version", version="summarize.py " + VERSION)
    return parser.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    files = discover(args.inputs)
    if not files:
        die("no metrics.csv under: " + " ".join(args.inputs), 2)
    rows = read_rows(files)
    if not rows:
        die("no metric rows in {} file(s)".format(len(files)), 2)
    derived = derived_values(rows)
    if derived:
        rows = rows + derived
    for row in rows:
        if not row["fs"] or not row["size_gib"]:
            warn("row without fs/size_gib: {} {}".format(row["phase"], row["metric"]))
            break
    groups = group_rows(rows, args.split_labels)
    columns, table_rows = table_for(groups, args.split_labels)
    if not columns:
        die("no groups with a filesystem and a size", 2)
    single_shot = {"baseline", "backup-stage", "lab", "fill"}
    for key, entry in groups.items():
        values = per_run_medians(entry)
        phase = key[-2]
        if phase in single_shot:
            continue
        if len(values) < args.min_runs:
            warn("{} {}: {} run(s), fewer than --min-runs {}".format(
                phase, key[-1], len(values), args.min_runs))
    out_dir = Path(args.out) if args.out else Path(args.inputs[0])
    if out_dir.is_file():
        out_dir = out_dir.parent
    markdown_path = write_outputs(out_dir, columns, table_rows, rows, files,
                                  args.split_labels, args.min_runs)
    if not args.quiet:
        print(markdown_path)
        print()
        print(markdown_path.read_text(encoding="utf-8"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
