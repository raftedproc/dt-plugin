#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=$(cd "$AWS_DIR/../.." && pwd)

pick_python() {
  local candidate tool shebang
  if command -v python3 > /dev/null && python3 -c 'import yaml, jinja2' 2> /dev/null; then
    command -v python3
    return 0
  fi
  for tool in ansible-playbook ansible; do
    if command -v "$tool" > /dev/null; then
      shebang=$(head -1 "$(command -v "$tool")")
      candidate=${shebang#\#!}
      candidate=${candidate%% *}
      if [ -x "$candidate" ] && "$candidate" -c 'import yaml, jinja2' 2> /dev/null; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
  done
  return 1
}

if ! PY=$(pick_python); then
  echo "FAIL  no python with PyYAML and Jinja2 (install them, or ansible-core, which brings both)"
  exit 1
fi

"$PY" - "$ROOT" <<'PY'
import importlib.util
import json
import re
import sys

import jinja2
import yaml

root = sys.argv[1]
failed = 0


def check(ok, message):
    global failed
    print(("PASS  " if ok else "FAIL  ") + message)
    if not ok:
        failed += 1


def load(path):
    with open(root + "/" + path, encoding="utf-8") as handle:
        return yaml.safe_load(handle)


grafana = load("ansible/roles/grafana/defaults/main.yml")
proxysql = load("ansible/roles/proxysql/defaults/main.yml")
demo_load = load("ansible/roles/demo_load/defaults/main.yml")
demo_vars = {**load("ansible/vars/demo_proxysql.yml"), **load("ansible/vars/demo_aws.yml")}

env = jinja2.Environment(undefined=jinja2.StrictUndefined, trim_blocks=True)
env.filters["to_json"] = json.dumps
loose = jinja2.Environment(trim_blocks=True)
loose.filters["to_json"] = json.dumps


def context(*layers):
    ctx = {}
    for layer in layers:
        ctx.update(layer)
    for _ in range(4):
        for key, value in list(ctx.items()):
            if isinstance(value, str) and "{{" in value:
                ctx[key] = loose.from_string(value).render(ctx)
    return ctx


def render(name, ctx):
    with open(root + "/ansible/roles/grafana/templates/" + name, encoding="utf-8") as handle:
        return env.from_string(handle.read()).render(ctx)


def panels(board):
    for panel in board.get("panels", []):
        yield panel
        for inner in panel.get("panels", []):
            yield inner


def sqls(panel):
    return [target.get("rawSql", "") for target in panel.get("targets", [])]


base = {"proxysql_replica_hostgroup": proxysql["proxysql_replica_hostgroup"], "proxysql_source_hostgroup": proxysql["proxysql_source_hostgroup"]}
stands = {
    "role defaults (inventories/magento)": context(base, grafana),
    "AWS demo (vars/demo_aws.yml)": context(base, grafana, demo_vars),
}
names = {"engineer": "cdc-demo-dashboard.json.j2", "demo": "cdc-demo-story-dashboard.json.j2"}
boards = {}
for stand, ctx in stands.items():
    for kind, name in names.items():
        try:
            boards[(stand, kind)] = json.loads(render(name, ctx))
            check(True, "%s dashboard renders to valid JSON with %s" % (kind, stand))
        except Exception as error:
            check(False, "%s dashboard with %s: %s" % (kind, stand, error))
if failed:
    sys.exit(1)

aws = "AWS demo (vars/demo_aws.yml)"
uids = {kind: boards[(aws, kind)]["uid"] for kind in names}
check(uids["engineer"] == "cdc-demo", "the engineer dashboard keeps uid cdc-demo")
check(uids["demo"] == grafana["grafana_home_dashboard_uid"] and uids["demo"] != uids["engineer"],
      "the demo dashboard has its own stable uid %s (grafana_home_dashboard_uid)" % uids["demo"])

columns = {"sample_ts", "captured_by"} | {column["name"] for column in grafana["grafana_metrics_columns"]}
with open(root + "/ansible/roles/grafana/tasks/metrics_store.yml", encoding="utf-8") as handle:
    store = handle.read()
report_block = store[store.index("grafana_report_table }}` ("):]
report_columns = set(re.findall(r"^\s+`([a-z_]+)` ", report_block, re.M))
known = columns | report_columns | {"query_id", "position", "label", "route", "innodb_ms", "duckdb_ms", "reference_rows",
                                     "replica_calls", "primary_calls", "primary_ms", "cdc_demo", "report_times"}
keywords = re.compile(r"\b[a-z][a-z0-9]*_[a-z0-9_]+\b")

for (stand, kind), board in boards.items():
    every = list(panels(board))
    ids = [panel["id"] for panel in every]
    check(len(ids) == len(set(ids)), "%s / %s: panel ids are unique" % (kind, stand))
    check(all(panel.get("title", "").isascii() for panel in every), "%s / %s: titles are English (ASCII)" % (kind, stand))
    series = [panel for panel in every if panel["type"] == "timeseries"]
    bad = [panel["title"] for panel in series
           if panel["fieldConfig"]["defaults"].get("min") != 0 or panel["fieldConfig"]["defaults"]["custom"].get("spanNulls") is not False]
    check(series and not bad, "%s / %s: every timeseries has min 0 and spanNulls false %s" % (kind, stand, bad or ""))
    unscoped = [panel["title"] for panel in series for sql in sqls(panel) if "captured_by = '" not in sql]
    check(not unscoped, "%s / %s: every time series reads one sampler (captured_by) %s" % (kind, stand, unscoped or ""))
    stale = [panel["title"] for panel in every if panel["type"] in ("stat", "table")
             for sql in sqls(panel) if " FROM " in sql and "INTERVAL" not in sql and "$__timeFilter" not in sql]
    check(not stale, "%s / %s: latest-value stats and tables are limited in time %s" % (kind, stand, stale or ""))
    unknown = set()
    for panel in every:
        for sql in sqls(panel):
            stripped = re.sub(r"'[^']*'|\"[^\"]*\"|`[^`]*`", " ", sql)
            unknown |= set(keywords.findall(stripped)) - known
    check(not unknown, "%s / %s: dashboard SQL only uses collector columns %s" % (kind, stand, sorted(unknown) or ""))

demo_board = boards[(aws, "demo")]
internals = ("duckdb_memory", "duckdb_database_bytes", "cdc_state", "proxy_connections", "mariadb_rss_bytes", "pending_bytes",
             "received_rate", "proxy_questions")
leaks = [panel["title"] for panel in panels(demo_board) for sql in sqls(panel) for word in internals if word in sql]
check(not leaks, "the demo dashboard has no internals panels %s" % (leaks or ""))
rows = [panel["title"] for panel in demo_board["panels"] if panel["type"] == "row"]
check(rows == ["Reports: InnoDB vs DuckDB replica", "OLTP is unaffected", "Replica keeps up", "Routing"],
      "the demo dashboard has the four story rows: %s" % rows)
stats = [panel for panel in demo_board["panels"] if panel["type"] == "stat" and panel["gridPos"]["y"] < 8]
check(len(stats) == 4, "the demo dashboard opens with four headline stats")
text = json.dumps(demo_board)
check("measured 16.12" in text and "m7g.2xlarge" in text, "static numbers carry their date and hardware")
check("0.3264" in text and "list price" in text, "the replica cost is the stated AWS list price")
default_demo = boards[("role defaults (inventories/magento)", "demo")]
cost = [sql for panel in panels(default_demo) if panel["title"].startswith("Analytics replica cost") for sql in sqls(panel)]
check(cost == ['SELECT NULL AS "USD per hour"'], "without AWS vars the cost stat shows no number")
engineer_titles = {panel["title"] for panel in panels(boards[(aws, "engineer")])}
for title in ("CDC applied, tx/s", "CDC received, tx/s", "CDC apply lag, s", "CDC backlog, records", "CDC backlog, bytes", "CDC state",
              "DuckDB memory", "DuckDB database size", "ProxySQL questions/s", "ProxySQL client connections", "Last samples",
              "Replicated rows/s", "OLTP write latency p95, ms", "Last sample age, s", "Average query time, hostgroup 30, ms",
              "Hostgroup 30 (DuckDB replica), queries/s", "Hostgroup 10 (primary), queries/s"):
    check(title in engineer_titles, "engineer dashboard keeps or adds '%s'" % title)
for entry in grafana["grafana_report_reference"]:
    check(not re.search(r"['\"\\\\]", entry["label"]), "reference label %s is safe inside SQL and JSON" % entry["query_id"])


def statement(stem):
    with open("%s/bench/queries/%s.sql" % (root, stem), encoding="utf-8") as handle:
        lines = [line for line in handle.read().splitlines() if not line.strip().startswith("--")]
    return " ".join(" ".join(lines).split()).rstrip(";")


users = {"app": proxysql["proxysql_source_hostgroup"]}
for user in demo_vars["proxysql_extra_users"]:
    users[user["username"]] = int(user["default_hostgroup"])
rules = [(re.compile(demo_vars["proxysql_report_pattern"]), proxysql["proxysql_replica_hostgroup"])]


def route(user, sql):
    for pattern, hostgroup in rules:
        if pattern.search(sql):
            return hostgroup
    return users[user]


report_user = demo_vars["demo_report_user"]
check(users.get(report_user) == proxysql["proxysql_replica_hostgroup"] == 30,
      "the demo report user '%s' has default_hostgroup 30 in ProxySQL" % report_user)
check(demo_load["demo_load_report_user"] == "{{ demo_report_user | default('report') }}", "the query stream logs in as the demo report user")
for stem in demo_load["demo_load_report_queries"]:
    check(route(report_user, statement(stem)) == 30, "report %s goes to hostgroup 30 under the demo routing" % stem)
for stem in demo_load["demo_load_app_queries"]:
    sql = statement(stem)
    check(route("app", sql) == 10 and not rules[0][0].search(sql), "index query %s is not routed: stays on hostgroup 10" % stem)
check(sorted(demo_load["demo_load_report_queries"] + demo_load["demo_load_app_queries"])
      == ["01_group_by_bucket", "02_range_filter", "03_order_by_k", "04_join_small", "05_aggregate_columns",
          "06_group_by_k1000", "07_top_n_by_sum", "08_scan_columns"],
      "the stream runs exactly the eight benchmark queries")
check(route("app", demo_vars["proxysql_verify_query"]) == 30, "the demo ProxySQL verify query matches the demo report rule")
like = re.compile("^" + ".*".join(re.escape(part) for part in demo_vars["proxysql_verify_digest_like"].split("%")) + "$")
check(all(like.match(digest) for digest in ("SELECT k %? AS bucket,COUNT(*) FROM sbtest3 WHERE id <=? GROUP BY bucket",
                                            "SELECT k %? AS bucket,COUNT(*) FROM sbtest3 WHERE id <= ? GROUP BY bucket")),
      "the demo verify digest pattern matches the normalized verify query")
check(proxysql["proxysql_extra_users"] == [] and proxysql["proxysql_verify_digest_like"] == "SELECT id,k FROM sbtest3 ORDER BY k%",
      "the benchmark ProxySQL defaults are unchanged (no extra users, same verify digest)")

with open(root + "/ansible/roles/demo_load/templates/cdc-demo-oltp.service.j2", encoding="utf-8") as handle:
    unit = handle.read()
check("password" not in unit.lower() and "--config-file=" in unit, "the sysbench unit keeps the password out of the command line")
check("--mysql-ignore-errors={{ demo_load_ignore_errors }}" in unit and demo_load["demo_load_ignore_errors"] == "1213,1020,1062"
      and "ignore-errors=all" not in unit, "sysbench ignores only deadlock, changed-record and duplicate-key errors")

spec = importlib.util.spec_from_file_location("collector", root + "/ansible/roles/grafana/files/cdc-demo-metrics.py")
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)
first = collector.parse_timestamp("2026-12-16 10:00:00.250000")
second = collector.parse_timestamp("2026-12-16 10:00:05.750000")
seconds = collector.elapsed_seconds(first, second)
check(seconds == 5.5, "elapsed time keeps fractions of a second (%s)" % seconds)
check(collector.rate(collector.delta(101100, 100000), seconds) == 200.0, "1100 commits in 5.5 s is 200.0 tx/s, not 220 or 183")
check(collector.rate(collector.delta(5, 100000), seconds) is None, "a counter reset gives no rate")
check(collector.elapsed_seconds(first, collector.parse_timestamp("2026-12-16 10:20:00")) is None, "a gap of 20 minutes gives no rate")
check(collector.elapsed_seconds(collector.parse_timestamp("2026-12-16 10:00:00"), second) == 5.75, "a timestamp without fractions still parses")
check(collector.average_ms(1500000, 10) == 150.0 and collector.average_ms(10, 0) is None, "average report time is time/calls")

now = 1797400000.0
journal = [
    "%.6f ip-10 sysbench[1]: [ 10s ] thds: 4 tps: 200.10 qps: 1200.60 (r/w/o: 0.00/800.40/400.20) lat (ms,95%%): 7.04 err/s: 0.00 reconn/s: 0.00" % (now - 15),
    "%.6f ip-10 sysbench[1]: [ 10s ] queue length: 0, concurrency: 1" % (now - 15),
    "%.6f ip-10 sysbench[1]: [ 20s ] thds: 4 tps: 199.90 qps: 1199.40 (r/w/o: 0.00/799.60/399.80) lat (ms,95%%): 26.20 err/s: 0.00 reconn/s: 0.00" % (now - 5),
    "%.6f ip-10 sysbench[1]: [ 20s ] queue length: 0, concurrency: 0" % (now - 5),
]
check(collector.parse_sysbench_p95(journal, now, 30) == 26.2, "sysbench p95 is read from the newest report line")
check(collector.parse_sysbench_p95(journal, now + 60, 30) is None, "a stale sysbench report gives no p95")
check(collector.parse_sysbench_p95(["-- No entries --"], now, 30) is None, "no sysbench output gives no p95")

digests = {
    "SELECT k %? AS bucket,COUNT(*) AS n_rows,SUM(id) AS sum_id FROM sbtest1 GROUP BY bucket ORDER BY bucket": "Q1",
    "SELECT COUNT(*) AS n_rows,MIN(id) AS min_id,MAX(id) AS max_id,SUM(k) AS sum_k FROM sbtest2 WHERE id BETWEEN ? AND ?": "Q2",
    "SELECT id,k FROM sbtest1 ORDER BY k LIMIT ?": "Q3",
    "SELECT d.bucket AS bucket,COUNT(*) AS n_rows,SUM(s.id) AS sum_id FROM sbtest3 AS s JOIN (SELECT ? AS bucket UNION ALL SELECT ?) AS d ON s.k %? = d.bucket GROUP BY d.bucket ORDER BY d.bucket": "Q4",
    "SELECT COUNT(*) AS n_rows,MIN(id) AS min_id,MAX(id) AS max_id,SUM(k) AS sum_k,AVG(k) AS avg_k,MAX(LENGTH(c)) AS max_c_len FROM sbtest4 WHERE k %? = ?": "Q5",
    "SELECT k %? AS b,COUNT(*) AS n_rows,AVG(LENGTH(c)) AS avg_c_len FROM sbtest5 GROUP BY b ORDER BY n_rows DESC LIMIT ?": "Q6",
    "SELECT k %? AS bucket,SUM(id) AS sum_id,COUNT(*) AS n_rows FROM sbtest6 GROUP BY bucket ORDER BY sum_id DESC LIMIT ?": "Q7",
    "SELECT COUNT(*) AS n_rows,SUM(k) AS sum_k,SUM(LENGTH(c)) AS sum_c_len,AVG(LENGTH(pad)) AS avg_pad_len FROM sbtest7": "Q8",
    "SELECT k %? AS bucket,COUNT(*) FROM sbtest3 WHERE id <= ? GROUP BY bucket": None,
    "SELECT c FROM sbtest1 WHERE id=?": None,
}
wrong = {text: collector.classify_digest(text) for text, expected in digests.items() if collector.classify_digest(text) != expected}
check(not wrong, "ProxySQL digests of 16.12 map to the benchmark queries %s" % (wrong or ""))
totals = collector.report_totals([["30", "report", "SELECT COUNT(*) AS n_rows,SUM(k) AS sum_k,SUM(LENGTH(c)) AS sum_c_len,AVG(LENGTH(pad)) AS avg_pad_len FROM sbtest7", "12", "2400000"]])
records = collector.report_records(totals, {("Q8", 30, "report"): (10, 2000000)}, second)
check(records and records[0]["interval_calls"] == 2 and records[0]["interval_time_us"] == 400000, "report deltas per query come from the last pass")
reset = collector.report_records(totals, {("Q8", 30, "report"): (50, 9000000)}, second)
check(reset[0]["interval_calls"] is None and reset[0]["interval_time_us"] is None, "a ProxySQL stats reset gives no report delta")

statements = []


def fake_query(query, database=None, defaults_file=None, socket=None, timeout=20):
    if query.startswith("INSERT"):
        statements.append(query)
        return ""
    if "UTC_TIMESTAMP(6); SHOW GLOBAL STATUS" in query:
        return "sample_ts\t2026-12-16 10:00:05.750000\nDuckdb_cdc_applied\t101100\nDuckdb_cdc_state\tRUNNING\nDuckdb_cdc_apply_lag_seconds\t0\n"
    if query.startswith("SELECT sample_ts,"):
        return "2026-12-16 10:00:00.250000\t100000\t100000\t100000\t1\t1\t1\t1\n"
    return ""


collector.run_query = fake_query
collector.oltp_p95_ms = lambda unit, age: 7.5
for scope, extra in (("analytics", []), ("client", ["--writer-defaults", "/x", "--oltp-defaults", "/y", "--proxy-defaults", "/z", "--oltp-unit", "u"])):
    statements.clear()
    collector.main(["--scope", scope, "--database", "cdc_demo", "--table", "metrics"] + extra)
    inserted = set()
    for sql in statements:
        if "`metrics`" in sql:
            inserted |= set(re.findall(r"`([a-z_0-9]+)`", sql.split("VALUES")[0])) - {"cdc_demo", "metrics"}
    check(inserted and inserted <= columns, "%s sampler only writes columns of the metrics table %s" % (scope, sorted(inserted - columns) or ""))
    check(any("'2026-12-16" in sql or re.search(r"'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{6}'", sql) for sql in statements),
          "%s sampler stores the read time with microseconds" % scope)
    if scope == "analytics":
        names = re.findall(r"`([a-z_0-9]+)`", statements[0].split("VALUES")[0])[2:]
        values = [item.strip() for item in statements[0].split("VALUES (", 1)[1].rstrip(")").split(", ")]
        row = dict(zip(names, values))
        check(row.get("applied_rate") == "200", "analytics sampler stores 1100 applied in 5.5 s as 200 tx/s (%s)" % row.get("applied_rate"))

print()
if failed:
    print("== FAILED: %d ==" % failed)
    sys.exit(1)
print("== OK: demo dashboard checks passed ==")
PY
