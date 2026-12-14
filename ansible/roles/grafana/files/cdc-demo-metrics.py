#!/usr/bin/env python3
"""Collect demo metrics for the CDC stand into <database>.<table>.

Two scopes are used by the grafana role:

  analytics  runs on the analytics host and reads the local MariaDB server:
             Duckdb_cdc_* status, the DuckDB memory counters (through the
             run_in_duckdb function) and the mariadbd resident memory.
  client     runs on the client/ProxySQL host: OLTP commit counters from the
             source and ProxySQL stats from the local admin interface, then
             inserts the row into the analytics database.

The script only reads the servers it samples. The only writes are the INSERT
of one sample row and the retention DELETE in the metrics table itself.
"""

import argparse
import os
import re
import subprocess
import sys

MARIADB = "mariadb"
IDENTIFIER = re.compile(r"^[A-Za-z0-9_]+$")
NUMBER = re.compile(r"\d+")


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
    if text == "":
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
    if text == "":
        return None
    try:
        return float(text)
    except ValueError:
        return None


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
    text = str(value).replace("\\", "\\\\").replace("'", "''")
    return "'" + text[:250] + "'"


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


def duckdb_number(expression):
    """Read one number from DuckDB through run_in_duckdb().

    run_in_duckdb returns DuckDB's own rendering of the result; the pragma
    rows we read carry exactly one number, so the first number is the value.
    """
    output = try_query(query="SELECT run_in_duckdb('%s')" % expression.replace("'", "''"))
    if not output:
        return None
    found = NUMBER.findall(output)
    return int(found[0]) if found else None


def previous_sample(args, columns, marker, connection):
    """Previous row of the same scope, for counter deltas."""
    projection = ", ".join("`%s`" % column for column in columns)
    query = (
        "SELECT TIMESTAMPDIFF(SECOND, sample_ts, UTC_TIMESTAMP()), %s "
        "FROM `%s`.`%s` WHERE %s IS NOT NULL "
        "ORDER BY sample_ts DESC LIMIT 1" % (projection, args.database, args.table, marker)
    )
    result = try_query(query=query, database=args.database, **connection)
    if not result:
        return None
    found = rows(result)
    if not found:
        return None
    line = found[0]
    values = [as_int(line[index + 1]) if index + 1 < len(line) else None for index in range(len(columns))]
    return {"seconds": as_int(line[0]), "values": values}


def add_rates(values, previous, definitions):
    """Fill rate columns from the deltas against the previous sample."""
    seconds = previous["seconds"] if previous else None
    for column, previous_index, rate_column in definitions:
        old = previous["values"][previous_index] if previous else None
        values[rate_column] = rate(delta(values.get(column), old), seconds)


def insert_sample(args, values, connection):
    """Insert one row; UTC_TIMESTAMP() keeps the series out of the server
    time zone."""
    literals = [sql_literal(values[column]) for column in values]
    statement = (
        "INSERT INTO `%s`.`%s` (`sample_ts`, %s) VALUES (UTC_TIMESTAMP(), %s)"
        % (args.database, args.table, ", ".join("`%s`" % column for column in values), ", ".join(literals))
    )
    if args.dry_run:
        log("dry run: " + statement)
        return
    run_query(query=statement, database=args.database, **connection)


def delete_old(args, connection):
    """Trim the series to the retention window."""
    if args.retention_hours <= 0:
        return
    statement = (
        "DELETE FROM `%s`.`%s` WHERE sample_ts < UTC_TIMESTAMP() - INTERVAL %d HOUR"
        % (args.database, args.table, args.retention_hours)
    )
    try_query(query=statement, database=args.database, **connection)


def collect_analytics(args):
    """Read CDC counters, DuckDB memory and the server RSS locally."""
    connection = {"socket": args.socket}
    status = status_map(try_query(query="SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'") or "")
    version = status_map(try_query(query="SHOW GLOBAL STATUS LIKE 'Duckdb_version'") or "")
    values = {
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
        "duckdb_version": version.get("Duckdb_version"),
        "mariadb_rss_bytes": mariadbd_rss_bytes(),
    }
    memory_limit = as_int((try_query(query="SELECT @@global.duckdb_memory_limit") or "").strip())
    values["duckdb_memory_usage"] = duckdb_number("SELECT memory_usage FROM pragma_database_size()")
    values["duckdb_memory_limit"] = duckdb_number("SELECT memory_limit FROM pragma_database_size()") or memory_limit
    values["duckdb_database_bytes"] = duckdb_number("SELECT database_size FROM pragma_database_size()")
    previous = previous_sample(args, ["applied", "received"], "applied", connection)
    add_rates(
        values,
        previous,
        [
            ("applied", 0, "applied_rate"),
            ("received", 1, "received_rate"),
        ],
    )
    insert_sample(args, values, connection)
    delete_old(args, connection)


def collect_client(args):
    """Read OLTP counters and ProxySQL stats, then write into the analytics
    database."""
    oltp_connection = {"defaults_file": args.oltp_defaults} if args.oltp_defaults else None
    values = {
        "captured_by": "client",
    }
    if oltp_connection:
        commits = status_map(try_query(query="SHOW GLOBAL STATUS LIKE 'Com_commit'", **oltp_connection) or "")
        rollbacks = status_map(try_query(query="SHOW GLOBAL STATUS LIKE 'Com_rollback'", **oltp_connection) or "")
        values["oltp_commits"] = as_int(commits.get("Com_commit"))
        values["oltp_rollbacks"] = as_int(rollbacks.get("Com_rollback"))
    proxy = {}
    if args.proxy_defaults:
        proxy_connection = {"defaults_file": args.proxy_defaults}
        proxy_status = rows(
            try_query(
                query=(
                    "SELECT variable_name, variable_value FROM stats_mysql_global "
                    "WHERE variable_name IN ('Questions', 'Client_Connections_connected')"
                ),
                **proxy_connection,
            )
            or ""
        )
        proxy = {row[0]: row[1] for row in proxy_status if len(row) >= 2}
        digest = rows(
            try_query(
                query=(
                    "SELECT hostgroup, SUM(count_star) FROM stats_mysql_query_digest "
                    "GROUP BY hostgroup"
                ),
                **proxy_connection,
            )
            or ""
        )
        for row in digest:
            if len(row) >= 2 and row[0] in ("10", "30"):
                proxy["hostgroup_" + row[0]] = row[1]
    values["proxy_questions"] = as_int(proxy.get("Questions"))
    values["proxy_connections"] = as_int(proxy.get("Client_Connections_connected"))
    values["proxy_hg10_queries"] = as_int(proxy.get("hostgroup_10"))
    values["proxy_hg30_queries"] = as_int(proxy.get("hostgroup_30"))
    writer_connection = {"defaults_file": args.writer_defaults}
    columns = [
        "oltp_commits",
        "oltp_rollbacks",
        "proxy_questions",
        "proxy_hg10_queries",
        "proxy_hg30_queries",
    ]
    previous = previous_sample(args, columns, "oltp_commits", writer_connection)
    add_rates(
        values,
        previous,
        [
            ("oltp_commits", 0, "oltp_tps_commits"),
            ("oltp_rollbacks", 1, "oltp_tps_rollbacks"),
            ("proxy_questions", 2, "proxy_questions_rate"),
            ("proxy_hg10_queries", 3, "proxy_hg10_rate"),
            ("proxy_hg30_queries", 4, "proxy_hg30_rate"),
        ],
    )
    commits_rate = values.pop("oltp_tps_commits", None)
    rollbacks_rate = values.pop("oltp_tps_rollbacks", None)
    if commits_rate is not None or rollbacks_rate is not None:
        values["oltp_tps"] = (commits_rate or 0.0) + (rollbacks_rate or 0.0)
    else:
        values["oltp_tps"] = None
    insert_sample(args, values, writer_connection)
    delete_old(args, writer_connection)


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Sample CDC demo metrics")
    parser.add_argument("--scope", choices=["analytics", "client"], required=True)
    parser.add_argument("--database", default="cdc_demo")
    parser.add_argument("--table", default="metrics")
    parser.add_argument("--socket", default="/run/mysqld/mysqld.sock")
    parser.add_argument("--oltp-defaults", default="")
    parser.add_argument("--proxy-defaults", default="")
    parser.add_argument("--writer-defaults", default="")
    parser.add_argument("--retention-hours", type=int, default=168)
    parser.add_argument("--dry-run", action="store_true", help="print the INSERT and exit")
    args = parser.parse_args(argv)
    for name, value in (("database", args.database), ("table", args.table)):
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
