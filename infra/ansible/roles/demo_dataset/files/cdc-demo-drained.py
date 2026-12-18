#!/usr/bin/env python3
import argparse
import json
import sys

DRAINED = 0
WAITING = 1
BROKEN = 2


def judge(status, binlogs, events_after, limit):
    state = status.get("Duckdb_cdc_state", "")
    if state != "RUNNING":
        return WAITING, "CDC state is %s" % (state or "unknown")
    for name in ("Duckdb_cdc_pending_records", "Duckdb_cdc_buffered_records"):
        if int(status.get(name, "1") or 1) != 0:
            return WAITING, "%s=%s" % (name, status.get(name))
    received = (status.get("Duckdb_cdc_received_file", ""), int(status.get("Duckdb_cdc_received_position", "0") or 0))
    applied = (status.get("Duckdb_cdc_applied_file", ""), int(status.get("Duckdb_cdc_applied_position", "0") or 0))
    if received != applied:
        return WAITING, "received %s:%d, applied %s:%d" % (received + applied)
    if not received[0] or received[1] < 4:
        return WAITING, "no received position yet"
    if received[0] not in binlogs:
        return BROKEN, "the source no longer has %s, the binlog CDC reads" % received[0]
    for name in binlogs[binlogs.index(received[0]):]:
        position = received[1] if name == received[0] else 4
        types = events_after(name, position, limit)
        if "Gtid" in types:
            return WAITING, "the source has transactions after %s:%d (in %s)" % (received[0], received[1], name)
        if len(types) >= limit:
            return WAITING, "more than %d events after %s:%d in %s" % (limit, received[0], received[1], name)
    return DRAINED, "applied everything up to %s:%d" % received


def main():
    parser = argparse.ArgumentParser(description="Exit 0 when CDC has applied every source transaction.")
    parser.add_argument("--socket", required=True)
    parser.add_argument("--source-cnf", required=True)
    parser.add_argument("--limit", type=int, default=2000)
    args = parser.parse_args()
    import pymysql

    local = pymysql.connect(unix_socket=args.socket, user="root")
    with local.cursor() as cur:
        cur.execute("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'")
        status = {k: v for k, v in cur.fetchall()}
    local.close()
    source = pymysql.connect(read_default_file=args.source_cnf, read_default_group="client", connect_timeout=10)
    with source.cursor() as cur:
        cur.execute("SHOW BINARY LOGS")
        binlogs = [row[0] for row in cur.fetchall()]

        def events_after(name, position, limit):
            cur.execute("SHOW BINLOG EVENTS IN %s FROM %s LIMIT %s", (name, position, limit))
            return [row[2] for row in cur.fetchall()]

        code, reason = judge(status, binlogs, events_after, args.limit)
    source.close()
    print(json.dumps({"drained": code == DRAINED, "reason": reason,
                      "applied_file": status.get("Duckdb_cdc_applied_file", ""),
                      "applied_position": status.get("Duckdb_cdc_applied_position", "")}))
    sys.exit(code)


if __name__ == "__main__":
    main()
