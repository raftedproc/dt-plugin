#!/usr/bin/env python3
"""Sample Duckdb_cdc_* server status once a second and stream it as CSV.

The script runs inside the client container (it needs pymysql only, which the
image ships) and connects to the replica over the compose network. One CSV
row is flushed per tick, so the controller can tail the file while a run is
in progress. Stop it by creating the --stop-file, by --max-seconds, or with
SIGTERM.
"""

from __future__ import annotations

import argparse
import csv
import os
import signal
import sys
import time
from datetime import datetime, timezone

import pymysql


class Stopper:
    """Cooperative stop flag shared with the signal handlers."""

    def __init__(self) -> None:
        self.stopping = False

    def handle(self, _signum: int, _frame: object) -> None:
        self.stopping = True


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Sample SHOW GLOBAL STATUS for CDC metrics once a second.",
    )
    parser.add_argument("--host", default="replica")
    parser.add_argument("--port", type=int, default=3306)
    parser.add_argument("--user", default="monitor")
    parser.add_argument("--database", default="")
    parser.add_argument("--interval", type=float, default=1.0)
    parser.add_argument("--max-seconds", type=float, default=0.0)
    parser.add_argument("--stop-file", default="")
    parser.add_argument("--prefix", action="append", default=None,
                        help="status variable prefix to keep (repeatable, default Duckdb_cdc)")
    parser.add_argument("--extra-vars", default="Threads_running,Threads_connected,Queries,Uptime",
                        help="comma separated additional status variables to keep")
    parser.add_argument("--require-prefix", action="store_true",
                        help="exit with code 3 when the first sample has no prefixed variable")
    parser.add_argument("--connect-timeout", type=float, default=5.0)
    parser.add_argument("--read-timeout", type=float, default=10.0)
    return parser.parse_args(argv)


def make_connection(args: argparse.Namespace) -> pymysql.connections.Connection:
    password = os.environ.get("BENCH_DB_PASSWORD")
    if not password:
        raise SystemExit("BENCH_DB_PASSWORD is not set")
    kwargs = {
        "host": args.host,
        "port": args.port,
        "user": args.user,
        "password": password,
        "connect_timeout": int(args.connect_timeout),
        "read_timeout": int(args.read_timeout),
        "write_timeout": int(args.read_timeout),
        "autocommit": True,
        "charset": "utf8mb4",
    }
    if args.database:
        kwargs["database"] = args.database
    return pymysql.connect(**kwargs)


def kept_names(rows: list[tuple[str, str]], prefixes: list[str],
               extras: set[str], prefixed: list[str]) -> dict[str, str]:
    """Return the status variables the summarizer cares about."""
    values: dict[str, str] = {}
    prefixed.clear()
    for name, value in rows:
        name = str(name)
        lowered = name.lower()
        is_prefixed = any(lowered.startswith(prefix) for prefix in prefixes)
        if is_prefixed or lowered in extras:
            values[name] = "" if value is None else str(value)
            if is_prefixed:
                prefixed.append(name)
    return values


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    prefixes = [item.lower() for item in (args.prefix or ["Duckdb_cdc"])]
    extras = {item.strip().lower() for item in args.extra_vars.split(",") if item.strip()}
    stopper = Stopper()
    signal.signal(signal.SIGTERM, stopper.handle)
    signal.signal(signal.SIGINT, stopper.handle)

    connection = make_connection(args)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    header: list[str] | None = None
    header_names: set[str] = set()
    reported_late: set[str] = set()
    started = time.monotonic()
    next_tick = started
    samples = 0
    errors = 0
    prefixed: list[str] = []

    while not stopper.stopping:
        if args.stop_file and os.path.exists(args.stop_file):
            break
        if args.max_seconds and time.monotonic() - started >= args.max_seconds:
            break
        try:
            with connection.cursor() as cursor:
                cursor.execute("SHOW GLOBAL STATUS")
                rows = cursor.fetchall()
            # The timestamp is read after the query so it describes the moment
            # the values were observed, not the moment the query was sent.
            tick = time.time()
            values = kept_names(rows, prefixes, extras, prefixed)
            if header is None:
                if args.require_prefix and not prefixed:
                    print("no status variable with the requested prefix: "
                          + ",".join(args.prefix or ["Duckdb_cdc"]), file=sys.stderr)
                    return 3
                header = ["epoch", "iso_utc"] + sorted(values)
                header_names = set(header[2:])
                writer.writerow(header)
            else:
                late = set(values) - header_names - reported_late
                for name in sorted(late):
                    print("warning: status variable " + name
                          + " appeared after the header and is not written to the CSV",
                          file=sys.stderr)
                    reported_late.add(name)
            writer.writerow([f"{tick:.6f}",
                             datetime.fromtimestamp(tick, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")]
                            + [values.get(name, "") for name in header[2:]])
            sys.stdout.flush()
            samples += 1
        except pymysql.MySQLError as exc:
            errors += 1
            print(f"sample failed: {exc}", file=sys.stderr)
            try:
                connection.close()
            except Exception:  # noqa: BLE001 - closing a broken socket is best effort
                pass
            try:
                connection = make_connection(args)
            except Exception as reconnect_error:  # noqa: BLE001
                print(f"reconnect failed: {reconnect_error}", file=sys.stderr)
                time.sleep(min(args.interval, 2.0))
        next_tick += args.interval
        delay = next_tick - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        else:
            next_tick = time.monotonic()

    print(f"sampler stopped: samples={samples} errors={errors}", file=sys.stderr)
    return 0 if samples else 1


if __name__ == "__main__":
    raise SystemExit(main())
