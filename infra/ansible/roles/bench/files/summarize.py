#!/usr/bin/env python3
"""Summarize one bench result directory into summary.json and summary.md."""

from __future__ import annotations

import json
import math
import re
import sys
from pathlib import Path


def parse_sysbench(text: str) -> dict:
    out: dict = {}
    match = re.search(r"transactions:\s+(\d+)\s+\(([\d.]+) per sec", text)
    if match:
        out["transactions"] = int(match.group(1))
        out["tps"] = float(match.group(2))
    match = re.search(r"queries:\s+(\d+)\s+\(([\d.]+) per sec", text)
    if match:
        out["queries"] = int(match.group(1))
        out["qps"] = float(match.group(2))
    for key, pattern in (("latency_avg_ms", r"avg:\s+([\d.]+)"),
                         ("latency_p95_ms", r"95th percentile:\s+([\d.]+)"),
                         ("latency_max_ms", r"max:\s+([\d.]+)")):
        match = re.search(pattern, text)
        if match:
            out[key] = float(match.group(1))
    match = re.search(r"ignored errors:\s+(\d+)", text)
    if match:
        out["ignored_errors"] = int(match.group(1))
    return out


def parse_queries(directory: Path) -> dict:
    latencies: list[int] = []
    runs = 0
    errors = 0
    for path in sorted(directory.glob("q.*")):
        for line in path.read_text(errors="replace").splitlines():
            parts = line.split()
            if len(parts) < 4 or parts[0] != "Q":
                continue
            runs += 1
            if parts[1] != "ok":
                errors += 1
                continue
            try:
                latencies.append(int(parts[2]))
            except ValueError:
                errors += 1
    if not runs:
        return {}
    latencies.sort()
    summary: dict = {"runs": runs, "ok": len(latencies), "errors": errors}
    if latencies:
        summary["mean_ms"] = round(sum(latencies) / len(latencies), 3)
        summary["p95_ms"] = latencies[max(math.ceil(len(latencies) * 0.95), 1) - 1]
        summary["max_ms"] = latencies[-1]
    return summary


def parse_cdc(directory: Path) -> dict:
    path = directory / "cdc.raw"
    if not path.exists():
        return {}
    by_second: dict[int, dict[str, int]] = {}
    states: set[str] = set()
    for line in path.read_text(errors="replace").splitlines():
        parts = line.split("|")
        if len(parts) != 3:
            continue
        try:
            second = int(parts[0])
        except ValueError:
            continue
        if parts[1] == "Duckdb_cdc_state":
            if parts[2]:
                states.add(parts[2])
            continue
        try:
            value = int(parts[2])
        except ValueError:
            continue
        by_second.setdefault(second, {})[parts[1]] = value
    series = {}
    for name in ("Duckdb_cdc_applied", "Duckdb_cdc_received", "Duckdb_cdc_pending_records"):
        points = [(second, values[name]) for second, values in sorted(by_second.items()) if name in values]
        if len(points) > 1:
            first, last = points[0], points[-1]
            changed = [i for i in range(1, len(points)) if points[i][1] != points[i - 1][1]]
            entry = {"first": first[1], "last": last[1]}
            if changed:
                begin, end = points[changed[0] - 1], points[changed[-1]]
                active = max(end[0] - begin[0], 1)
                entry["per_sec"] = round((end[1] - begin[1]) / active, 1)
                entry["active_s"] = active
            else:
                entry["per_sec"] = 0.0
                entry["active_s"] = 0
            entry["window_s"] = max(last[0] - first[0], 1)
            series[name] = entry
    return {"counters": series, "states": sorted(states)}


def main() -> int:
    directory = Path(sys.argv[1])
    directory.mkdir(parents=True, exist_ok=True)
    summary: dict = {"directory": str(directory)}
    sysbench_path = directory / "sysbench.txt"
    if sysbench_path.exists():
        summary["sysbench"] = parse_sysbench(sysbench_path.read_text(errors="replace"))
    queries = parse_queries(directory)
    if queries:
        summary["queries"] = queries
    cdc = parse_cdc(directory)
    if cdc:
        summary["cdc"] = cdc
    (directory / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    lines = [f"# {directory.name}", ""]
    if "sysbench" in summary:
        lines.append("sysbench: " + ", ".join(f"{key}={value}" for key, value in summary["sysbench"].items()))
    if "queries" in summary:
        lines.append("queries: " + ", ".join(f"{key}={value}" for key, value in summary["queries"].items()))
    if "cdc" in summary:
        lines.append("cdc: " + json.dumps(summary["cdc"], sort_keys=True))
    (directory / "summary.md").write_text("\n".join(lines) + "\n")
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
