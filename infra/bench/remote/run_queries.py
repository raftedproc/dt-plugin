#!/usr/bin/env python3
"""Run the analytical query set against one or two MariaDB endpoints.

The script runs inside the client container: it needs pymysql, which the
image ships, and the compose network names (replica, source, proxysql). It
records one CSV row per query execution.

Timing covers the query and the fetch only. The connection is opened before
the timer starts, and every query gets untimed warm-up executions on every
connection, recorded with phase "warmup".

With --also TARGET=HOST:PORT the script compares two endpoints: both keep one
connection, and every (round, query) unit runs on both endpoints back to back
in ABBA order, with the query order of each round shuffled from a recorded
seed. Without it the endpoint is measured alone, optionally by several
workers.

--report CSV... reads finished CSV files and prints per-query statistics and
bootstrap ratio intervals; it needs no database driver.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import os
import random
import statistics
import sys
import threading
import time
from pathlib import Path

P95_MIN_SAMPLES = 20
FIELDNAMES = ["phase", "target", "query", "pass", "position", "started_epoch",
              "latency_ms", "rows", "status", "error"]


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run bench/queries/*.sql against one endpoint (or two, interleaved) and write CSV.",
    )
    parser.add_argument("--host")
    parser.add_argument("--port", type=int, default=3306)
    parser.add_argument("--user", default="app")
    parser.add_argument("--database", default="cdc_bench")
    parser.add_argument("--target",
                        help="label written into the CSV, e.g. replica-direct")
    parser.add_argument("--also", action="append", default=[], metavar="TARGET=HOST:PORT",
                        help="second endpoint measured interleaved with the first (repeatable)")
    parser.add_argument("--queries-dir")
    parser.add_argument("--queries", default="",
                        help="comma separated file stems; default: every *.sql")
    parser.add_argument("--repeats", type=int, default=20,
                        help="measurement passes over the query set")
    parser.add_argument("--warmup", type=int, default=1,
                        help="untimed warm-up executions per query and connection")
    parser.add_argument("--concurrency", type=int, default=1)
    parser.add_argument("--duration", type=float, default=0.0,
                        help="soft time cap for the measurement, seconds")
    parser.add_argument("--max-rows", type=int, default=100000)
    parser.add_argument("--connect-timeout", type=float, default=10.0)
    parser.add_argument("--timeout", type=float, default=300.0,
                        help="read timeout for one query, seconds")
    parser.add_argument("--seed", type=int, default=None,
                        help="seed for the query order and the bootstrap (default: clock)")
    parser.add_argument("--bootstrap", type=int, default=2000,
                        help="bootstrap resamples for the ratio intervals")
    parser.add_argument("--ratio", action="append", default=[], metavar="NUM/DEN",
                        help="ratio of the median latency of target NUM to target DEN (repeatable)")
    parser.add_argument("--report", nargs="+", metavar="CSV",
                        help="print statistics for finished CSV files and exit")
    parser.add_argument("--stats-output", default="",
                        help="write the statistics as JSON to this file")
    parser.add_argument("--output", default="-")
    args = parser.parse_args(argv)
    if args.report is None:
        for name in ("host", "target", "queries_dir"):
            if not getattr(args, name):
                parser.error("--" + name.replace("_", "-") + " is required")
    return args


def load_queries(directory: str, selected: str) -> list[tuple[str, str]]:
    wanted = set()
    for item in selected.split(","):
        item = item.strip()
        if item.endswith(".sql"):
            item = item[:-4]
        if item:
            wanted.add(item)
    queries: list[tuple[str, str]] = []
    for path in sorted(Path(directory).glob("*.sql")):
        if wanted and path.stem not in wanted:
            continue
        text = path.read_text(encoding="utf-8").strip()
        lines = [line for line in text.splitlines() if not line.strip().startswith("--")]
        text = "\n".join(lines).strip()
        if not text:
            continue
        queries.append((path.stem, text))
    if not queries:
        raise SystemExit(f"no queries found in {directory}" + (f" for {selected}" if selected else ""))
    return queries


def connect(args: argparse.Namespace, host: str, port: int):
    import pymysql

    password = os.environ.get("BENCH_DB_PASSWORD")
    if not password:
        raise SystemExit("BENCH_DB_PASSWORD is not set")
    kwargs = {
        "host": host,
        "port": port,
        "user": args.user,
        "password": password,
        "connect_timeout": int(args.connect_timeout),
        "read_timeout": int(args.timeout),
        "write_timeout": int(args.timeout),
        "autocommit": True,
        "charset": "utf8mb4",
    }
    if args.database:
        kwargs["database"] = args.database
    return pymysql.connect(**kwargs)


class Endpoint:
    def __init__(self, target: str, host: str, port: int) -> None:
        self.target = target
        self.host = host
        self.port = port
        self.conn = None
        self.warmed: set[str] = set()

    def close(self) -> None:
        if self.conn is not None:
            try:
                self.conn.close()
            except Exception:  # noqa: BLE001
                pass
        self.conn = None
        self.warmed = set()


def parse_also(items: list[str]) -> list[Endpoint]:
    endpoints: list[Endpoint] = []
    for item in items:
        label, separator, address = item.partition("=")
        host, separator2, port = address.rpartition(":")
        if not (label and separator and host and separator2 and port.isdigit()):
            raise SystemExit(f"--also expects TARGET=HOST:PORT, got {item!r}")
        endpoints.append(Endpoint(label, host, int(port)))
    return endpoints


class Scheduler:
    """Hands out (pass, query) tasks while the duration budget allows."""

    def __init__(self, queries: list[tuple[str, str]], repeats: int, duration: float) -> None:
        self.queries = queries
        self.repeats = max(1, repeats)
        self.duration = duration
        self.started = time.monotonic()
        self.index = 0
        self.closed = False
        self.lock = threading.Lock()

    def next_task(self) -> tuple[int, tuple[str, str]] | None:
        with self.lock:
            if self.closed:
                return None
            pass_no, query_index = divmod(self.index, len(self.queries))
            if pass_no >= self.repeats:
                self.closed = True
                return None
            if (self.duration and pass_no >= 1 and query_index == 0
                    and time.monotonic() - self.started >= self.duration):
                self.closed = True
                return None
            self.index += 1
            return pass_no, self.queries[query_index]


def execute(conn, statement: str, max_rows: int) -> int:
    with conn.cursor() as cursor:
        cursor.execute(statement)
        if max_rows > 0:
            rows = cursor.fetchmany(max_rows)
        else:
            rows = cursor.fetchall()
    return len(rows)


def percentile(sorted_values: list[float], percent: float) -> float:
    if len(sorted_values) == 1:
        return sorted_values[0]
    position = (len(sorted_values) - 1) * percent / 100.0
    lower = int(math.floor(position))
    upper = int(math.ceil(position))
    if lower == upper:
        return sorted_values[lower]
    return sorted_values[lower] + (sorted_values[upper] - sorted_values[lower]) * (position - lower)


def describe(values: list[float]) -> dict[str, object]:
    if not values:
        return {"n": 0}
    ordered = sorted(values)
    count = len(ordered)
    result: dict[str, object] = {
        "n": count,
        "min": ordered[0],
        "median": statistics.median(ordered),
        "max": ordered[-1],
        "p95_available": count >= P95_MIN_SAMPLES,
    }
    result["p95"] = percentile(ordered, 95) if count >= P95_MIN_SAMPLES else None
    return result


def ratio_interval(numerator: dict[tuple, float], denominator: dict[tuple, float],
                   rng: random.Random, iterations: int) -> dict[str, object]:
    common = sorted(set(numerator) & set(denominator), key=repr)
    paired = bool(common) and len(common) == len(numerator) == len(denominator)
    num_values = list(numerator.values())
    den_values = list(denominator.values())
    result: dict[str, object] = {
        "paired": paired,
        "n_numerator": len(num_values),
        "n_denominator": len(den_values),
        "iterations": iterations,
        "ratio": None, "ci_low": None, "ci_high": None,
    }
    if not num_values or not den_values:
        return result
    point_den = statistics.median(den_values)
    if point_den <= 0:
        return result
    result["ratio"] = statistics.median(num_values) / point_den
    if len(num_values) < 2 or len(den_values) < 2 or iterations < 1:
        return result
    samples: list[float] = []
    if paired:
        pairs = [(numerator[key], denominator[key]) for key in common]
        for _ in range(iterations):
            drawn = [pairs[rng.randrange(len(pairs))] for _ in pairs]
            den = statistics.median(item[1] for item in drawn)
            if den > 0:
                samples.append(statistics.median(item[0] for item in drawn) / den)
    else:
        for _ in range(iterations):
            num = statistics.median(num_values[rng.randrange(len(num_values))] for _ in num_values)
            den = statistics.median(den_values[rng.randrange(len(den_values))] for _ in den_values)
            if den > 0:
                samples.append(num / den)
    if samples:
        samples.sort()
        result["ci_low"] = percentile(samples, 2.5)
        result["ci_high"] = percentile(samples, 97.5)
    return result


def build_report(rows: list[dict[str, str]], ratios: list[str], seed: int,
                 iterations: int) -> dict[str, object]:
    latencies: dict[tuple[str, str], dict[tuple, float]] = {}
    attempts: dict[tuple[str, str], int] = {}
    errors: dict[tuple[str, str], int] = {}
    for row in rows:
        if row.get("phase") != "measure":
            continue
        key = (row["target"], row["query"])
        attempts[key] = attempts.get(key, 0) + 1
        if row.get("status", "ok") != "ok":
            errors[key] = errors.get(key, 0) + 1
            continue
        latencies.setdefault(key, {})[(row.get("source", ""), row["pass"], row["query"])] = float(row["latency_ms"])
    stats = []
    for (target, query) in sorted(latencies.keys() | attempts.keys()):
        entry = describe(list(latencies.get((target, query), {}).values()))
        entry.update({"target": target, "query": query,
                      "attempts": attempts.get((target, query), 0),
                      "errors": errors.get((target, query), 0)})
        stats.append(entry)
    rng = random.Random(seed)
    comparisons = []
    queries = sorted({query for (_, query) in latencies})
    for spec in ratios:
        numerator_target, _, denominator_target = spec.partition("/")
        if not numerator_target or not denominator_target:
            raise SystemExit(f"--ratio expects NUM/DEN, got {spec!r}")
        for query in queries:
            entry = ratio_interval(latencies.get((numerator_target, query), {}),
                                   latencies.get((denominator_target, query), {}), rng, iterations)
            entry.update({"numerator": numerator_target, "denominator": denominator_target,
                          "query": query})
            comparisons.append(entry)
    return {"seed": seed, "p95_min_samples": P95_MIN_SAMPLES, "confidence": 0.95,
            "method": "percentile bootstrap of the ratio of medians",
            "stats": stats, "ratios": comparisons}


def format_number(value: object) -> str:
    return "n/a" if value is None else f"{float(value):.2f}"


def format_report(report: dict[str, object]) -> str:
    lines = ["| target | query | n | errors | min ms | median ms | p95 ms | max ms |",
             "|---|---|---:|---:|---:|---:|---:|---:|"]
    for item in report["stats"]:  # type: ignore[union-attr]
        p95 = format_number(item.get("p95")) if item.get("p95_available") else "n/a (n<%d)" % P95_MIN_SAMPLES
        lines.append(f"| {item['target']} | {item['query']} | {item['n']} | {item['errors']} | "
                     f"{format_number(item.get('min'))} | {format_number(item.get('median'))} | "
                     f"{p95} | {format_number(item.get('max'))} |")
    if report["ratios"]:
        lines += ["", f"ratio of medians, 95% percentile bootstrap CI, seed {report['seed']}", "",
                  "| numerator / denominator | query | ratio | CI low | CI high | n num | n den | paired |",
                  "|---|---|---:|---:|---:|---:|---:|---|"]
        for item in report["ratios"]:  # type: ignore[union-attr]
            lines.append(f"| {item['numerator']} / {item['denominator']} | {item['query']} | "
                         f"{format_number(item['ratio'])} | {format_number(item['ci_low'])} | "
                         f"{format_number(item['ci_high'])} | {item['n_numerator']} | "
                         f"{item['n_denominator']} | {'yes' if item['paired'] else 'no'} |")
    return "\n".join(lines) + "\n"


def default_seed(args: argparse.Namespace) -> int:
    return args.seed if args.seed is not None else int(time.time()) % 2147483647


def run_report(args: argparse.Namespace) -> int:
    rows: list[dict[str, str]] = []
    for index, name in enumerate(args.report):
        with open(name, encoding="utf-8", newline="") as handle:
            for row in csv.DictReader(handle):
                row["source"] = str(index)
                rows.append(row)
    ratios = list(args.ratio)
    report = build_report(rows, ratios, default_seed(args), args.bootstrap)
    emit_report(args, report)
    return 0


def emit_report(args: argparse.Namespace, report: dict[str, object],
                stream=None) -> None:
    if args.stats_output:
        with open(args.stats_output, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=2, sort_keys=True)
            handle.write("\n")
    print(format_report(report), file=stream or sys.stdout, end="")


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.report is not None:
        return run_report(args)
    if args.concurrency < 1 or args.concurrency > 64:
        raise SystemExit("--concurrency must be between 1 and 64")
    extra = parse_also(args.also)
    if extra and args.concurrency != 1:
        raise SystemExit("--also needs --concurrency 1: overlapping queries would distort the comparison")
    queries = load_queries(args.queries_dir, args.queries)
    seed = default_seed(args)
    rng = random.Random(seed)
    results: list[dict[str, object]] = []
    lock = threading.Lock()

    def record(phase: str, target: str, pass_no: int, position: int, name: str,
               started_epoch: float, latency_ms: float, rows: int, status: str, error: str) -> None:
        with lock:
            results.append({
                "phase": phase,
                "target": target,
                "query": name,
                "pass": pass_no,
                "position": position,
                "started_epoch": f"{started_epoch:.6f}",
                "latency_ms": f"{latency_ms:.3f}",
                "rows": rows,
                "status": status,
                "error": error,
            })

    def run_one(endpoint: Endpoint, phase: str, pass_no: int, position: int,
                name: str, statement: str) -> None:
        started_epoch = time.time()
        latency_ms = 0.0
        rows = 0
        status = "ok"
        error = ""
        try:
            if endpoint.conn is None:
                endpoint.conn = connect(args, endpoint.host, endpoint.port)
                endpoint.warmed = set()
            started_epoch = time.time()
            started = time.perf_counter()
            rows = execute(endpoint.conn, statement, args.max_rows)
            latency_ms = (time.perf_counter() - started) * 1000.0
        except Exception as exc:  # noqa: BLE001 - one broken query must not stop the run
            status = "error"
            error = str(exc).replace("\n", " ")[:300]
            endpoint.close()
        record(phase, endpoint.target, pass_no, position, name, started_epoch,
               latency_ms, rows, status, error)

    def warm_up(endpoint: Endpoint, name: str, statement: str) -> None:
        if name in endpoint.warmed:
            return
        for index in range(max(0, args.warmup)):
            run_one(endpoint, "warmup", index, 0, name, statement)
            if endpoint.conn is None:
                return
        endpoint.warmed.add(name)

    first = Endpoint(args.target, args.host, args.port)
    measured_started = time.monotonic()

    if extra:
        endpoints = [first] + extra
        for name, statement in queries:
            for endpoint in endpoints:
                warm_up(endpoint, name, statement)
        started = time.monotonic()
        unit = 0
        for pass_no in range(max(1, args.repeats)):
            if (args.duration and pass_no >= 1
                    and time.monotonic() - started >= args.duration):
                break
            order = list(range(len(queries)))
            rng.shuffle(order)
            for query_index in order:
                name, statement = queries[query_index]
                if len(endpoints) == 2:
                    sequence = endpoints if unit % 4 in (0, 3) else endpoints[::-1]
                else:
                    shift = unit % len(endpoints)
                    sequence = endpoints[shift:] + endpoints[:shift]
                    if (unit // len(endpoints)) % 2:
                        sequence = sequence[::-1]
                for position, endpoint in enumerate(sequence):
                    warm_up(endpoint, name, statement)
                    run_one(endpoint, "measure", pass_no, position, name, statement)
                unit += 1
        for endpoint in endpoints:
            endpoint.close()
    else:
        scheduler = Scheduler(queries, args.repeats, args.duration)

        def worker() -> None:
            endpoint = Endpoint(args.target, args.host, args.port)
            while True:
                task = scheduler.next_task()
                if task is None:
                    break
                pass_no, (name, statement) = task
                warm_up(endpoint, name, statement)
                run_one(endpoint, "measure", pass_no, 0, name, statement)
            endpoint.close()

        threads = [threading.Thread(target=worker, name=f"query-{index}")
                   for index in range(min(args.concurrency, max(1, len(queries))))]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
    measured_seconds = time.monotonic() - measured_started

    results.sort(key=lambda row: (str(row["phase"]), int(row["pass"]), str(row["query"]),
                                  int(row["position"]), str(row["target"])))
    if args.output == "-":
        handle = sys.stdout
        close_handle = False
    else:
        handle = open(args.output, "w", encoding="utf-8", newline="")
        close_handle = True
    writer = csv.DictWriter(handle, fieldnames=FIELDNAMES, lineterminator="\n")
    writer.writeheader()
    writer.writerows(results)
    if close_handle:
        handle.close()
    else:
        handle.flush()

    measured_rows = [row for row in results if row["phase"] == "measure"]
    errors = [row for row in measured_rows if row["status"] != "ok"]
    targets = [first.target] + [endpoint.target for endpoint in extra]
    print(f"targets={','.join(targets)} queries={len(queries)} executions={len(measured_rows)} "
          f"errors={len(errors)} elapsed={measured_seconds:.1f}s seed={seed} "
          f"order={'abba' if extra else 'single'}", file=sys.stderr)
    ratios = list(args.ratio)
    if extra and not ratios:
        ratios = [f"{extra[0].target}/{first.target}"]
    report = build_report([{key: str(value) for key, value in row.items()} for row in results],
                          ratios, seed, args.bootstrap)
    emit_report(args, report, sys.stderr)
    if errors:
        failed = sorted({str(row["query"]) for row in errors})
        print("failed queries: " + ", ".join(failed), file=sys.stderr)
    # 0 = every execution succeeded, 3 = some executions failed (the run is
    # usable, failed latencies must not be reported as measurements),
    # 1 = nothing was measured.
    if not measured_rows:
        return 1
    if errors:
        return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
