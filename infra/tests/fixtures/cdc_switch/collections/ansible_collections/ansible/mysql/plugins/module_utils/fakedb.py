import json
import re


def load(path):
    with open(path) as handle:
        return json.load(handle)


def save(path, db):
    with open(path, "w") as handle:
        json.dump(db, handle, indent=1)


def advance(db):
    pending = db.get("pending") or []
    if not pending:
        return
    step = pending.pop(0)
    if isinstance(step, str):
        step = {"state": step}
    db["state"] = step["state"]
    db["error"] = step.get("error", "")
    db["connected"] = step.get("connected", 1 if step["state"] == "RUNNING" else 0)
    db["pending"] = pending


def switch(db, value):
    enabled = str(value).upper() in ("ON", "1", "TRUE")
    db["enabled"] = enabled
    script = db.get("on_script" if enabled else "off_script")
    db["pending"] = list(script or (["RUNNING"] if enabled else ["STOPPED"]))
    db.setdefault("log", []).append("SET duckdb_cdc_enabled=%s" % ("ON" if enabled else "OFF"))


def status_rows(db):
    return [
        {"Variable_name": "Duckdb_cdc_state", "Value": db.get("state", "STOPPED")},
        {"Variable_name": "Duckdb_cdc_error", "Value": db.get("error", "")},
        {"Variable_name": "Duckdb_cdc_source_connected", "Value": str(db.get("connected", 0))},
    ]


def variable_rows(db):
    if not db.get("plugin_loaded", True):
        return []
    return [
        {"Variable_name": "duckdb_cdc_enabled", "Value": "ON" if db.get("enabled") else "OFF"},
        {"Variable_name": "duckdb_cdc_source_file", "Value": db.get("source_file", "")},
    ]


def run(db, query, args):
    text = " ".join(query.split())
    db.setdefault("log", []).append(text + (" " + json.dumps(args) if args else ""))
    loaded = db.get("plugin_loaded", True)
    if text.startswith("SELECT @@global.duckdb_cdc_enabled"):
        if not loaded:
            raise RuntimeError("Unknown system variable 'duckdb_cdc_enabled'")
        return [{"cdc_enabled": 1 if db.get("enabled") else 0}], False
    match = re.match(r"SHOW GLOBAL STATUS LIKE '([^']+)'", text)
    if match:
        if not loaded:
            return [], False
        advance(db)
        pattern = "^" + re.escape(match.group(1)).replace("%", ".*").replace("_", ".") + "$"
        return [row for row in status_rows(db) if re.match(pattern, row["Variable_name"], re.I)], False
    match = re.match(r"SHOW GLOBAL VARIABLES LIKE '([^']+)'", text)
    if match:
        return [row for row in variable_rows(db) if row["Variable_name"] == match.group(1)], False
    if text.startswith("SHOW GLOBAL VARIABLES WHERE Variable_name IN"):
        names = re.findall(r"'([^']+)'", text)
        return [row for row in variable_rows(db) if row["Variable_name"] in names], False
    if "information_schema.PLUGINS" in text:
        return [{"PLUGIN_NAME": name, "PLUGIN_STATUS": status} for name, status in db.get("plugins", [])], False
    if "information_schema.TABLES" in text:
        return [{"table_name": name} for name in sorted(db.get("tables", {})) if "'%s'" % name in text], False
    match = re.match(r"DELETE FROM `_duckdb_cdc`.`(\w+)` WHERE `stream` = %s", text)
    if match:
        if db.get("enabled") or db.get("state", "STOPPED") != "STOPPED":
            raise RuntimeError("DELETE while the stream is %s" % db.get("state"))
        rows = db["tables"][match.group(1)]
        left = [row for row in rows if row != args[0]]
        db["tables"][match.group(1)] = left
        return [], len(left) != len(rows)
    match = re.match(r"SELECT COUNT\(\*\) AS (\w+) FROM `_duckdb_cdc`.`(\w+)` WHERE `stream` = %s", text)
    if match:
        return [{match.group(1): len([row for row in db["tables"][match.group(2)] if row == args[0]])}], False
    if text == "SHOW MASTER STATUS":
        answers = db.get("master") or []
        if not answers:
            return [], False
        return [answers.pop(0) if len(answers) > 1 else answers[0]], False
    raise RuntimeError("the fake server does not know the query: %s" % text)
