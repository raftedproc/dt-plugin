#!/usr/bin/env python3
"""Collect demo metrics for the CDC stand into <database>.<table>.

Two scopes are used by the grafana role:

  analytics  runs on the analytics host and reads the local MariaDB server:
             Duckdb_cdc_* status, the DuckDB memory counters (through the
             run_in_duckdb function) and the mariadbd resident memory.
  client     runs on the client/ProxySQL host: OLTP commit counters from the
             source, ProxySQL stats from the local admin interface and the
             sysbench p95 latency from the load generator journal, then
             inserts the rows into the analytics database.

The script only reads the servers it samples. The only writes are the INSERT
of the sample rows and the retention DELETE in the demo tables themselves.
"""

import argparse
import datetime
import os
import re
import subprocess
import sys
import time

MARIADB = "mariadb"
IDENTIFIER = re.compile(r"^[A-Za-z0-9_]+$")
NUMBER = re.compile(r"\d+")
TIMESTAMP_FORMAT = "%Y-%m-%d %H:%M:%S.%f"
MAX_RATE_GAP_SECONDS = 600.0
SYSBENCH_P95 = re.compile(r"lat \(ms,95%\):\s*([0-9]+(?:\.[0-9]+)?)")
REPORT_QUERIES = (
    ("Q3", re.compile(r"^SELECT\s+id\s*,\s*k\s+FROM\s+sbtest1\s+ORDER\s+BY\s+k\b", re.I)),
    ("Q1", re.compile(r"^SELECT\s+k\s*%.*\bFROM\s+sbtest1\s+GROUP\s+BY\s+bucket\b", re.I)),
    ("Q2", re.compile(r"^SELECT\s+COUNT\(\*\).*\bFROM\s+sbtest2\s+WHERE\s+id\s+BETWEEN\b", re.I)),
    ("Q4", re.compile(r"^SELECT\s+d\.bucket\b.*\bFROM\s+sbtest3\s+AS\s+s\s+JOIN\b", re.I)),
    ("Q5", re.compile(r"^SELECT\s+COUNT\(\*\).*\bFROM\s+sbtest4\s+WHERE\s+k\s*%", re.I)),
    ("Q6", re.compile(r"^SELECT\s+k\s*%.*\bFROM\s+sbtest5\s+GROUP\s+BY\s+b\b", re.I)),
    ("Q7", re.compile(r"^SELECT\s+k\s*%.*\bFROM\s+sbtest6\s+GROUP\s+BY\s+bucket\b", re.I)),
    ("Q8", re.compile(r"^SELECT\s+COUNT\(\*\).*\bFROM\s+sbtest7\s*;?\s*$", re.I)),
)


class SamplerError(RuntimeError):
    """A query that the sampler cannot continue without."""


def log(message):
    print("cdc-demo-metrics: %s" % message, file=sys.stderr)


def run_query(query, database=None, defaults_file=None, socket=None, timeout=20):
    """Run one mariadb client query and return the batch output."""
    argv = [MARIADB]
    if defaults_file:
        argv.append("--defaults-file=" + defaults_file)
    if socket:
        argv.append("--socket=" + socket)
    argv += ["--batch", "--skip-column-names", "--execute", query]
    if database:
        argv.append(database)
    try:
        process = subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise SamplerError(str(error)) from error
    if process.returncode != 0:
        raise SamplerError(process.stderr.strip()[:400] or "mariadb exited with %d" % process.returncode)
    return process.stdout


def try_query(**kwargs):
    """Run a query that is allowed to fail: a missing source is NULL, not a
    failed pass."""
    try:
        return run_query(**kwargs)
    except (OSError, subprocess.SubprocessError, SamplerError) as error:
        log("skipped query (%s): %s" % (str(kwargs.get("query", "?"))[:70], error))
        return None


def rows(output):
    """Split batch output into tab separated rows."""
    result = []
    for line in (output or "").splitlines():
        if line.strip() == "":
            continue
        result.append(line.split("\t"))
    return result


def status_map(output):
    """Turn SHOW GLOBAL STATUS output into a name to value dict."""
    mapping = {}
    for row in rows(output):
        if len(row) >= 2:
            mapping[row[0]] = row[1]
    return mapping


def as_int(value):
    if value is None:
        return None
    text = str(value).strip()
    if text == "" or text == "NULL":
        return None
    try:
        return int(text)
    except ValueError:
        try:
            return int(float(text))
        except ValueError:
            return None


def as_float(value):
    if value is None:
        return None
    text = str(value).strip()
    if text == "" or text == "NULL":
        return None
    try:
        return float(text)
    except ValueError:
        return None


def parse_timestamp(value):
    if value is None:
        return None
    text = str(value).strip()
    if not text or text == "NULL":
        return None
    if "." not in text:
        text += ".000000"
    try:
        return datetime.datetime.strptime(text, TIMESTAMP_FORMAT)
    except ValueError:
        return None


def format_timestamp(moment):
    return moment.strftime(TIMESTAMP_FORMAT)


def utc_from_epoch(seconds):
    return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).replace(tzinfo=None)


def elapsed_seconds(previous, current):
    if previous is None or current is None:
        return None
    seconds = (current - previous).total_seconds()
    if seconds <= 0 or seconds > MAX_RATE_GAP_SECONDS:
        return None
    return seconds


def delta(current, previous):
    """Counter delta; a reset counter is reported as unknown."""
    if current is None or previous is None:
        return None
    if current < previous:
        return None
    return current - previous


def rate(change, seconds):
    if change is None or seconds is None or seconds <= 0:
        return None
    return float(change) / float(seconds)


def average_ms(time_us_change, calls_change):
    if time_us_change is None or not calls_change:
        return None
    return float(time_us_change) / float(calls_change) / 1000.0


def sql_literal(value):
    """Render a python value as a MariaDB literal."""
    if value is None:
        return "NULL"
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        text = "%.6f" % value
        return text.rstrip("0").rstrip(".") or "0"
    if isinstance(value, datetime.datetime):
        return "'" + format_timestamp(value) + "'"
    text = str(value).replace("\\", "\\\\").replace("'", "''")
    return "'" + text[:250] + "'"


def classify_digest(digest_text):
    text = (digest_text or "").strip()
    for query_id, pattern in REPORT_QUERIES:
        if pattern.search(text):
            return query_id
    return None


def parse_sysbench_p95(lines, now_epoch, max_age_seconds):
    for line in reversed(list(lines)):
        found = SYSBENCH_P95.search(line)
        if not found:
            continue
        fields = line.split(None, 1)
        stamp = as_float(fields[0]) if fields else None
        if stamp is None or now_epoch - stamp > max_age_seconds:
            return None
        return float(found.group(1))
    return None


def oltp_p95_ms(unit, max_age_seconds):
    try:
        process = subprocess.run(
            ["journalctl", "--unit", unit, "--output", "short-unix", "--no-pager", "--lines", "20", "--quiet"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        log("cannot read the %s journal: %s" % (unit, error))
        return None
    if process.returncode != 0:
        log("cannot read the %s journal: %s" % (unit, process.stderr.strip()[:200]))
        return None
    return parse_sysbench_p95(process.stdout.splitlines(), time.time(), max_age_seconds)


def mariadbd_rss_bytes():
    """Resident memory of the MariaDB server process (None off Linux)."""
    try:
        entries = os.listdir("/proc")
    except OSError:
        return None
    total = 0
    for entry in entries:
        if not entry.isdigit():
            continue
        try:
            with open("/proc/%s/comm" % entry, encoding="utf-8") as handle:
                if handle.read().strip() not in ("mariadbd", "mysqld"):
                    continue
            with open("/proc/%s/status" % entry, encoding="utf-8") as handle:
                for line in handle:
                    if line.startswith("VmRSS:"):
                        total += int(line.split()[1]) * 1024
                        break
        except OSError:
            continue
    return total or None


def duckdb_number(expression, connection):
    """Read one number from DuckDB through run_in_duckdb().

    run_in_duckdb returns DuckDB's own rendering of the result; the pragma
    rows we read carry exactly one number, so the first number is the value.
    """
    output = try_query(query="SELECT run_in_duckdb('%s')" % expression.replace("'", "''"), **connection)
    if not output:
        return None
    found = NUMBER.findall(output)
    return int(found[0]) if found else None


def previous_sample(args, scope, columns, connection):
    """Previous row of the same scope, for counter deltas."""
    projection = ", ".join("`%s`" % column for column in columns)
    query = (
        "SELECT sample_ts, %s FROM `%s`.`%s` WHERE captured_by = '%s' "
        "ORDER BY sample_ts DESC LIMIT 1" % (projection, args.database, args.table, scope)
    )
    found = rows(try_query(query=query, database=args.database, **connection))
    if not found:
        return None
    line = found[0]
    values = {}
    for index, column in enumerate(columns):
        values[column] = as_int(line[index + 1]) if index + 1 < len(line) else None
    return {"sample_ts": parse_timestamp(line[0]), "values": values}


def add_rates(values, previous, sample_ts, definitions):
    """Fill rate columns from the deltas against the previous sample."""
    seconds = elapsed_seconds(previous["sample_ts"], sample_ts) if previous else None
    for column, rate_column in definitions:
        old = previous["values"].get(column) if previous else None
        values[rate_column] = rate(delta(values.get(column), old), seconds)
    return seconds


def insert_rows(args, table, columns, records, connection):
    if not records:
        return
    tuples = ", ".join("(%s)" % ", ".join(sql_literal(record.get(column)) for column in columns) for record in records)
    statement = "INSERT INTO `%s`.`%s` (%s) VALUES %s" % (
        args.database,
        table,
        ", ".join("`%s`" % column for column in columns),
        tuples,
    )
    if args.dry_run:
        print(statement)
        return
    run_query(query=statement, database=args.database, **connection)


def insert_sample(args, values, connection):
    insert_rows(args, args.table, list(values), [values], connection)


def delete_old(args, connection):
    """Trim the series to the retention window."""
    if args.retention_hours <= 0 or args.dry_run:
        return
    for table in (args.table, args.report_table):
        statement = (
            "DELETE FROM `%s`.`%s` WHERE sample_ts < UTC_TIMESTAMP(6) - INTERVAL %d HOUR"
            % (args.database, table, args.retention_hours)
        )
        try_query(query=statement, database=args.database, **connection)


def collect_analytics(args):
    """Read CDC counters, DuckDB memory and the server RSS locally."""
    connection = {"socket": args.socket}
    status = status_map(
        try_query(
            query=(
                "SELECT 'sample_ts', UTC_TIMESTAMP(6); "
                "SHOW GLOBAL STATUS WHERE Variable_name LIKE 'Duckdb\\_cdc\\_%' OR Variable_name = 'Duckdb_version'"
            ),
            **connection,
        )
    )
    sample_ts = parse_timestamp(status.get("sample_ts")) or utc_from_epoch(time.time())
    values = {
        "sample_ts": sample_ts,
        "captured_by": "analytics",
        "cdc_state": status.get("Duckdb_cdc_state"),
        "cdc_error": status.get("Duckdb_cdc_error"),
        "source_connected": as_int(status.get("Duckdb_cdc_source_connected")),
        "applied": as_int(status.get("Duckdb_cdc_applied")),
        "received": as_int(status.get("Duckdb_cdc_received")),
        "pending_records": as_int(status.get("Duckdb_cdc_pending_records")),
        "pending_bytes": as_int(status.get("Duckdb_cdc_pending_bytes")),
        "buffered_records": as_int(status.get("Duckdb_cdc_buffered_records")),
        "lag_seconds": as_float(status.get("Duckdb_cdc_apply_lag_seconds")),
        "pending_age_seconds": as_float(status.get("Duckdb_cdc_pending_age_seconds")),
        "src_transactions": as_int(status.get("Duckdb_cdc_src_transactions")),
        "row_changes": as_int(status.get("Duckdb_cdc_row_changes")),
        "rows_inserted": as_int(status.get("Duckdb_cdc_rows_inserted")),
        "rows_deleted": as_int(status.get("Duckdb_cdc_rows_deleted")),
        "duckdb_version": status.get("Duckdb_version"),
        "mariadb_rss_bytes": mariadbd_rss_bytes(),
    }
    memory_limit = as_int((try_query(query="SELECT @@global.duckdb_memory_limit", **connection) or "").strip())
    values["duckdb_memory_usage"] = duckdb_number("SELECT memory_usage FROM pragma_database_size()", connection)
    values["duckdb_memory_limit"] = (
        duckdb_number("SELECT memory_limit FROM pragma_database_size()", connection) or memory_limit
    )
    values["duckdb_database_bytes"] = duckdb_number("SELECT database_size FROM pragma_database_size()", connection)
    counters = ["applied", "received", "src_transactions", "row_changes", "rows_inserted", "rows_deleted"]
    previous = previous_sample(args, "analytics", counters, connection)
    add_rates(values, previous, sample_ts, [(column, column + "_rate") for column in counters])
    insert_sample(args, values, connection)
    delete_old(args, connection)


def read_proxy(proxy_connection):
    proxy = status_map(
        try_query(
            query=(
                "SELECT variable_name, variable_value FROM stats_mysql_global "
                "WHERE variable_name IN ('Questions', 'Client_Connections_connected')"
            ),
            **proxy_connection,
        )
    )
    hostgroups = {}
    for row in rows(
        try_query(
            query=(
                "SELECT hostgroup, SUM(count_star), SUM(sum_time) FROM stats_mysql_query_digest "
                "GROUP BY hostgroup"
            ),
            **proxy_connection,
        )
    ):
        if len(row) >= 3:
            hostgroups[row[0]] = (as_int(row[1]), as_int(row[2]))
    digests = rows(
        try_query(
            query=(
                "SELECT hostgroup, username, digest_text, SUM(count_star), SUM(sum_time) "
                "FROM stats_mysql_query_digest WHERE digest_text LIKE 'SELECT%' "
                "GROUP BY hostgroup, username, digest_text"
            ),
            **proxy_connection,
        )
    )
    return proxy, hostgroups, digests


def report_totals(digests):
    totals = {}
    for row in digests:
        if len(row) < 5:
            continue
        query_id = classify_digest(row[2])
        hostgroup = as_int(row[0])
        calls = as_int(row[3])
        time_us = as_int(row[4])
        if query_id is None or hostgroup is None or calls is None or time_us is None:
            continue
        key = (query_id, hostgroup, row[1])
        old_calls, old_time = totals.get(key, (0, 0))
        totals[key] = (old_calls + calls, old_time + time_us)
    return totals


def report_records(totals, previous, sample_ts, previous_ts=None):
    if previous_ts is not None and elapsed_seconds(previous_ts, sample_ts) is None:
        previous = {}
    records = []
    for (query_id, hostgroup, username), (calls, time_us) in sorted(totals.items()):
        old = previous.get((query_id, hostgroup, username))
        interval_calls = delta(calls, old[0]) if old else None
        interval_time = delta(time_us, old[1]) if old and interval_calls is not None else None
        if interval_time is None:
            interval_calls = None
        records.append(
            {
                "sample_ts": sample_ts,
                "query_id": query_id,
                "hostgroup": hostgroup,
                "username": username,
                "calls": calls,
                "sum_time_us": time_us,
                "interval_calls": interval_calls,
                "interval_time_us": interval_time,
            }
        )
    return records


def previous_reports(args, connection):
    query = (
        "SELECT query_id, hostgroup, username, calls, sum_time_us, sample_ts FROM `%s`.`%s` "
        "WHERE sample_ts = (SELECT MAX(sample_ts) FROM `%s`.`%s`)"
        % (args.database, args.report_table, args.database, args.report_table)
    )
    previous = {}
    previous_ts = None
    for row in rows(try_query(query=query, database=args.database, **connection)):
        if len(row) >= 5:
            previous[(row[0], as_int(row[1]), row[2])] = (as_int(row[3]), as_int(row[4]))
        if len(row) >= 6:
            previous_ts = parse_timestamp(row[5])
    return previous, previous_ts


def collect_client(args):
    """Read OLTP counters and ProxySQL stats, then write into the analytics
    database."""
    started = time.time()
    values = {"captured_by": "client"}
    if args.oltp_defaults:
        oltp = status_map(
            try_query(
                query="SHOW GLOBAL STATUS WHERE Variable_name IN ('Com_commit', 'Com_rollback')",
                defaults_file=args.oltp_defaults,
            )
        )
        values["oltp_commits"] = as_int(oltp.get("Com_commit"))
        values["oltp_rollbacks"] = as_int(oltp.get("Com_rollback"))
    proxy, hostgroups, digests = ({}, {}, [])
    if args.proxy_defaults:
        proxy, hostgroups, digests = read_proxy({"defaults_file": args.proxy_defaults})
    sample_ts = utc_from_epoch((started + time.time()) / 2.0)
    values["sample_ts"] = sample_ts
    values["proxy_questions"] = as_int(proxy.get("Questions"))
    values["proxy_connections"] = as_int(proxy.get("Client_Connections_connected"))
    for hostgroup, prefix in ((args.source_hostgroup, "proxy_hg10"), (args.report_hostgroup, "proxy_hg30")):
        calls, time_us = hostgroups.get(str(hostgroup), (None, None))
        values[prefix + "_queries"] = calls
        values[prefix + "_time_us"] = time_us
    if args.oltp_unit:
        values["oltp_p95_ms"] = oltp_p95_ms(args.oltp_unit, args.p95_max_age)
    writer_connection = {"defaults_file": args.writer_defaults}
    counters = [
        "oltp_commits",
        "oltp_rollbacks",
        "proxy_questions",
        "proxy_hg10_queries",
        "proxy_hg30_queries",
        "proxy_hg10_time_us",
        "proxy_hg30_time_us",
    ]
    previous = previous_sample(args, "client", counters, writer_connection)
    seconds = add_rates(
        values,
        previous,
        sample_ts,
        [
            ("oltp_commits", "oltp_tps"),
            ("proxy_questions", "proxy_questions_rate"),
            ("proxy_hg10_queries", "proxy_hg10_rate"),
            ("proxy_hg30_queries", "proxy_hg30_rate"),
        ],
    )
    for prefix in ("proxy_hg10", "proxy_hg30"):
        old = previous["values"] if previous and seconds is not None else {}
        values[prefix + "_avg_ms"] = average_ms(
            delta(values.get(prefix + "_time_us"), old.get(prefix + "_time_us")),
            delta(values.get(prefix + "_queries"), old.get(prefix + "_queries")),
        )
    insert_sample(args, values, writer_connection)
    if args.proxy_defaults:
        previous_totals, previous_ts = previous_reports(args, writer_connection)
        if previous_ts is None:
            previous_totals = {}
        records = report_records(report_totals(digests), previous_totals, sample_ts, previous_ts)
        insert_rows(
            args,
            args.report_table,
            ["sample_ts", "query_id", "hostgroup", "username", "calls", "sum_time_us", "interval_calls", "interval_time_us"],
            records,
            writer_connection,
        )
    delete_old(args, writer_connection)


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Sample CDC demo metrics")
    parser.add_argument("--scope", choices=["analytics", "client"], required=True)
    parser.add_argument("--database", default="cdc_demo")
    parser.add_argument("--table", default="metrics")
    parser.add_argument("--report-table", default="report_times")
    parser.add_argument("--socket", default="/run/mysqld/mysqld.sock")
    parser.add_argument("--oltp-defaults", default="")
    parser.add_argument("--proxy-defaults", default="")
    parser.add_argument("--writer-defaults", default="")
    parser.add_argument("--oltp-unit", default="")
    parser.add_argument("--p95-max-age", type=float, default=30.0)
    parser.add_argument("--source-hostgroup", type=int, default=10)
    parser.add_argument("--report-hostgroup", type=int, default=30)
    parser.add_argument("--retention-hours", type=int, default=168)
    parser.add_argument("--dry-run", action="store_true", help="print the INSERT statements and exit")
    args = parser.parse_args(argv)
    for name, value in (("database", args.database), ("table", args.table), ("report-table", args.report_table)):
        if not IDENTIFIER.match(value):
            parser.error("%s must be a simple SQL identifier, got %r" % (name, value))
    if args.scope == "client" and not args.writer_defaults:
        parser.error("--writer-defaults is required for --scope client")
    return args


def main(argv=None):
    args = parse_args(argv)
    try:
        if args.scope == "analytics":
            collect_analytics(args)
        else:
            collect_client(args)
    except SamplerError as error:
        log("cannot store the sample: %s" % error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
