#!/usr/bin/env python3
"""Run the analytical query set against one MariaDB endpoint.

The script runs inside the client container: it needs pymysql, which the
image ships, and the compose network names (replica, source, proxysql). It
records one CSV row per query execution, including the warmup pass, so the
host-side summarizer can report both the warmup and the measurement window.
"""

from __future__ import annotations

import argparse
import csv
import os
import sys
import threading
import time
from pathlib import Path

import pymysql


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run bench/queries/*.sql against one endpoint and write CSV.",
    )
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, default=3306)
    parser.add_argument("--user", default="app")
    parser.add_argument("--database", default="cdc_bench")
    parser.add_argument("--target", required=True,
                        help="label written into the CSV, e.g. replica-direct")
    parser.add_argument("--queries-dir", required=True)
    parser.add_argument("--queries", default="",
                        help="comma separated file stems; default: every *.sql")
    parser.add_argument("--repeats", type=int, default=5,
                        help="measurement passes over the query set")
    parser.add_argument("--warmup", type=int, default=1,
                        help="warmup passes, excluded from the report")
    parser.add_argument("--concurrency", type=int, default=1)
    parser.add_argument("--duration", type=float, default=0.0,
                        help="soft time cap for the measurement, seconds")
    parser.add_argument("--max-rows", type=int, default=100000)
    parser.add_argument("--connect-timeout", type=float, default=10.0)
    parser.add_argument("--timeout", type=float, default=300.0,
                        help="read timeout for one query, seconds")
    parser.add_argument("--output", default="-")
    return parser.parse_args(argv)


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


def connect(args: argparse.Namespace) -> pymysql.connections.Connection:
    password = os.environ.get("BENCH_DB_PASSWORD")
    if not password:
        raise SystemExit("BENCH_DB_PASSWORD is not set")
    kwargs = {
        "host": args.host,
        "port": args.port,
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


def execute(conn: pymysql.connections.Connection, statement: str, max_rows: int) -> int:
    with conn.cursor() as cursor:
        cursor.execute(statement)
        if max_rows > 0:
            rows = cursor.fetchmany(max_rows)
        else:
            rows = cursor.fetchall()
    return len(rows)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.concurrency < 1 or args.concurrency > 64:
        raise SystemExit("--concurrency must be between 1 and 64")
    queries = load_queries(args.queries_dir, args.queries)
    results: list[dict[str, object]] = []
    lock = threading.Lock()

    def record(phase: str, pass_no: int, name: str, started_epoch: float,
               latency_ms: float, rows: int, status: str, error: str) -> None:
        with lock:
            results.append({
                "phase": phase,
                "target": args.target,
                "query": name,
                "pass": pass_no,
                "started_epoch": f"{started_epoch:.6f}",
                "latency_ms": f"{latency_ms:.3f}",
                "rows": rows,
                "status": status,
                "error": error,
            })

    def run_one(conn_holder: list[pymysql.connections.Connection | None],
                phase: str, pass_no: int, name: str, statement: str) -> None:
        conn = conn_holder[0]
        started_epoch = time.time()
        started = time.perf_counter()
        rows = 0
        status = "ok"
        error = ""
        try:
            if conn is None:
                conn = connect(args)
                conn_holder[0] = conn
            rows = execute(conn, statement, args.max_rows)
        except Exception as exc:  # noqa: BLE001 - one broken query must not stop the run
            status = "error"
            error = str(exc).replace("\n", " ")[:300]
            try:
                if conn is not None:
                    conn.close()
            except Exception:  # noqa: BLE001
                pass
            conn_holder[0] = None
        latency_ms = (time.perf_counter() - started) * 1000.0
        record(phase, pass_no, name, started_epoch, latency_ms, rows, status, error)

    warmup_started = time.monotonic()
    warmup_holder: list[pymysql.connections.Connection | None] = [None]
    for pass_no in range(max(0, args.warmup)):
        for name, statement in queries:
            run_one(warmup_holder, "warmup", pass_no, name, statement)
    if warmup_holder[0] is not None:
        try:
            warmup_holder[0].close()
        except Exception:  # noqa: BLE001
            pass
        warmup_holder[0] = None
    if args.warmup:
        print(f"warmup: {args.warmup} pass(es) in {time.monotonic() - warmup_started:.1f}s",
              file=sys.stderr)

    scheduler = Scheduler(queries, args.repeats, args.duration)
    measured_started = time.monotonic()

    def worker() -> None:
        holder: list[pymysql.connections.Connection | None] = [None]
        while True:
            task = scheduler.next_task()
            if task is None:
                break
            pass_no, (name, statement) = task
            run_one(holder, "measure", pass_no, name, statement)
        if holder[0] is not None:
            try:
                holder[0].close()
            except Exception:  # noqa: BLE001
                pass

    threads = [threading.Thread(target=worker, name=f"query-{index}")
               for index in range(min(args.concurrency, max(1, len(queries))))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    measured_seconds = time.monotonic() - measured_started

    results.sort(key=lambda row: (str(row["phase"]), int(row["pass"]), str(row["query"])))
    fieldnames = ["phase", "target", "query", "pass", "started_epoch",
                  "latency_ms", "rows", "status", "error"]
    if args.output == "-":
        handle = sys.stdout
        close_handle = False
    else:
        handle = open(args.output, "w", encoding="utf-8", newline="")
        close_handle = True
    writer = csv.DictWriter(handle, fieldnames=fieldnames, lineterminator="\n")
    writer.writeheader()
    writer.writerows(results)
    if close_handle:
        handle.close()
    else:
        handle.flush()

    measured_rows = [row for row in results if row["phase"] == "measure"]
    errors = [row for row in measured_rows if row["status"] != "ok"]
    print(f"target={args.target} queries={len(queries)} executions={len(measured_rows)} "
          f"errors={len(errors)} elapsed={measured_seconds:.1f}s", file=sys.stderr)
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
