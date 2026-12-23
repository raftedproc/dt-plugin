import json
import subprocess
import sys
import traceback

import cdc_plugin_integration as c

STATEMENTS = [
    "CREATE USER app@'%' IDENTIFIED BY 'verysecret'",
    'GRANT SELECT ON cdc_test.* TO app',
    "SET PASSWORD FOR app = PASSWORD('verysecret')",
    'CREATE ROLE reader',
    'REVOKE SELECT ON cdc_test.* FROM app',
    'RENAME USER app TO app2',
    'DROP USER app2',
    'ANALYZE TABLE t',
    'OPTIMIZE TABLE t',
    'FLUSH TABLES',
    'CREATE VIEW w AS SELECT * FROM t WHERE v > 1',
    'CREATE OR REPLACE VIEW w AS SELECT id FROM t',
    'CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW INSERT INTO u VALUES(NEW.id + 1000, NEW.v)',
    'INSERT INTO t VALUES(20,20)',
    'CREATE PROCEDURE p() UPDATE t SET v=v+1 WHERE id=20',
    'CALL p()',
    'CREATE FUNCTION f() RETURNS INT NO SQL RETURN 1',
    'CREATE EVENT e ON SCHEDULE EVERY 1 DAY DISABLE DO DELETE FROM t',
    'CREATE INDEX iv ON t(v)',
    'ALTER TABLE t ADD UNIQUE INDEX uv(v, id), ALGORITHM=INPLACE, LOCK=NONE',
    "ALTER TABLE t COMMENT='x', AUTO_INCREMENT=100",
    'ALTER TABLE t ENGINE=InnoDB',
    'ALTER TABLE x ADD UNIQUE(b)',
    "INSERT INTO x VALUES(1,'a'),(2,'b')",
    "UPDATE x SET b='c' WHERE id=1",
    'ALTER TABLE t DROP INDEX uv, DROP KEY iv',
    "SET NAMES utf8mb4; ALTER TABLE x ADD COLUMN `\u0438\u043c\u044f` INT",
    "SET NAMES utf8mb4; ALTER TABLE x ADD INDEX `\u043f\u043e \u0438\u043c\u0435\u043d\u0438`(\u0438\u043c\u044f) COMMENT '\u0438\u043d\u0434\u0435\u043a\u0441'",
    'INSERT INTO x VALUES(3,3,3)',
    "SET NAMES utf8mb4; DROP INDEX `\u043f\u043e \u0438\u043c\u0435\u043d\u0438` ON x",
    'DROP TRIGGER tr',
    'DROP VIEW w',
    'DROP PROCEDURE p',
    'DROP FUNCTION f',
    'DROP EVENT e',
    "SET GLOBAL event_scheduler=ON; CREATE EVENT once ON SCHEDULE AT NOW() DO INSERT INTO t VALUES(40,40); DO SLEEP(2)",
    'DROP ROLE reader',
    'UPDATE t SET v=v+1',
]
ROWS = ('INSERT', 'UPDATE', 'CALL', 'SET NAMES utf8mb4; ALTER TABLE x ADD COLUMN')


def stopped(label, message):
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': ' + values['duckdb_cdc_error'], message in values['duckdb_cdc_error'])


def several_databases():
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'].append('--duckdb-cdc-include-tables=cdc_test.*')
    c.start('target')


def skipped(selected):
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.x(id INT PRIMARY KEY, b BLOB)')
    c.sql('target', 'CREATE TABLE cdc_test.x(id INT PRIMARY KEY, b BLOB) ENGINE=DuckDB')
    if selected:
        several_databases()
    c.enable()
    for statement in STATEMENTS:
        c.sql('source', 'USE cdc_test; ' + statement)
    c.drain('rows between statements that change no rows', ('t', 'u', 'x'))
    expected = 1 + sum(1 for statement in STATEMENTS if not statement.startswith(ROWS))
    c.check('every statement is counted', c.status()['duckdb_cdc_skipped_ddl'], str(expected))
    c.check('the event has run and is gone', c.sql('source', "SELECT COUNT(*) FROM cdc_test.t WHERE id=40; "
            "SELECT COUNT(*) FROM information_schema.EVENTS"), ['1', '0'])
    log = c.log_text()
    c.check('every statement is in the log', log.count('not run on the target: '), expected)
    c.check('a view is a warning', '[Warning] DuckDB DT: not run on the target: CREATE VIEW cdc_test.w at ' in log)
    c.check('no password in the log', 'verysecret' in log, False)
    c.stop('target')
    c.start('target')
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(30,30)')
    c.drain('after a restart', ('t', 'u', 'x'))


def one_database():
    skipped(False)


def tables():
    skipped(True)


def unique():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.q(id INT PRIMARY KEY, v INT, UNIQUE KEY uv(v), KEY iv(v))')
    c.sql('target', 'CREATE TABLE cdc_test.q(id INT PRIMARY KEY, v INT, UNIQUE KEY uv(v), KEY iv(v)) ENGINE=DuckDB')
    c.enable()
    c.sql('source', 'ALTER TABLE cdc_test.q DROP INDEX iv; INSERT INTO cdc_test.q VALUES(1,1)')
    c.drain('a dropped index that is not unique', ('t', 'q'))
    c.sql('source', 'ALTER TABLE cdc_test.q DROP INDEX UV; INSERT INTO cdc_test.q VALUES(2,1)')
    c.drain('a unique index that the target still had', ('t', 'q'))
    index = "SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_NAME='q' AND INDEX_NAME<>'PRIMARY' AND NON_UNIQUE=0"
    c.check('it is dropped there', c.sql('target', index), ['0'])
    c.sql('target', 'SET NAMES utf8mb4; SET SESSION sql_log_bin=0; CREATE UNIQUE INDEX `\u0438\u043c\u044f` ON cdc_test.q(id, v)')
    c.sql('source', 'SET NAMES utf8mb4; SET SESSION sql_log_bin=0; CREATE UNIQUE INDEX `\u0438\u043c\u044f` ON cdc_test.q(id, v); '
          'SET SESSION sql_log_bin=1; DROP INDEX `\u0418\u041c\u042f` ON cdc_test.q; INSERT INTO cdc_test.q VALUES(3,1)')
    c.drain('a unique index named in another letter case', ('t', 'q'))
    c.check('it is dropped too', c.sql('target', index), ['0'])


def mixed():
    c.setup()
    c.enable()
    c.sql('source', 'ALTER TABLE cdc_test.t ADD INDEX iv(v), DROP PRIMARY KEY')
    stopped('an index together with a primary key', 'ALTER')


SCENARIOS = {'one_database': one_database, 'tables': tables, 'unique': unique, 'mixed': mixed}

if __name__ == '__main__':
    if len(sys.argv) == 1:
        codes = [subprocess.run([sys.executable, '-B', __file__, name]).returncode for name in SCENARIOS]
        sys.exit(1 if any(codes) else 0)
    scenario, code = sys.argv[1], 0
    try:
        SCENARIOS[scenario]()
        for node in ('target', 'source'):
            c.stop(node)
        c.SUMMARY['status'] = 'pass'
    except Exception:
        c.SUMMARY['status'] = 'fail'
        c.SUMMARY['error'] = traceback.format_exc()
        print(c.SUMMARY['error'], file=sys.stderr)
        code = 1
    finally:
        for proc in c.SERVERS.values():
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    (c.ROOT / ('dt-skipped-ddl-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
