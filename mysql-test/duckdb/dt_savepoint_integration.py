import json
import subprocess
import sys
import traceback

import cdc_plugin_integration as c

TABLES = ('t', 'u', 'p', 'ch', 'plain')
FUNCTION = '''DELIMITER //
USE cdc_test//
CREATE FUNCTION again(n INT) RETURNS INT BEGIN
INSERT INTO t VALUES(n, 0); SAVEPOINT s; INSERT INTO t VALUES(n + 1, 0); RETURN 1; END//
'''


def prepare(selected):
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; SET GLOBAL log_bin_trust_function_creators=1; USE cdc_test; '
          'CREATE TABLE p(id INT PRIMARY KEY, v INT) ENGINE=InnoDB; '
          'CREATE TABLE ch(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE) '
          'ENGINE=InnoDB; CREATE TABLE plain(id INT PRIMARY KEY) ENGINE=MyISAM')
    c.sql('source', 'SET SESSION sql_log_bin=0;\n' + FUNCTION)
    c.sql('target', 'USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY, v INT) ENGINE=DuckDB; '
          'CREATE TABLE ch(id INT PRIMARY KEY, p INT) ENGINE=DuckDB; '
          'CREATE TABLE plain(id INT PRIMARY KEY) ENGINE=DuckDB')
    if selected:
        c.stop('target')
        c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target']
                                if not flag.startswith('--duckdb-cdc-database=')]
        c.COMMANDS['target'] += ['--duckdb-cdc-include-tables=cdc_test.*']
        c.start('target')
    c.enable()


def step(name, statements):
    c.sql('source', 'USE cdc_test; START TRANSACTION; ' + statements)
    c.drain(name, TABLES)


def ids(table):
    return c.sql('target', 'SELECT id FROM cdc_test.' + table + ' WHERE id>=100 ORDER BY id')


def savepoints(selected):
    prepare(selected)
    step('a savepoint', 'INSERT INTO t VALUES(100,1); SAVEPOINT s1; INSERT INTO t VALUES(101,1); COMMIT')
    step('released', 'INSERT INTO t VALUES(102,1); SAVEPOINT s1; INSERT INTO t VALUES(103,1); RELEASE SAVEPOINT s1; '
         'COMMIT')
    step('rolled back without a trace in the log', 'INSERT INTO t VALUES(104,1); SAVEPOINT s1; '
         'INSERT INTO t VALUES(105,1); ROLLBACK TO s1; INSERT INTO t VALUES(106,1); COMMIT')
    step('rolled back in the log', 'INSERT INTO t VALUES(107,1); SAVEPOINT s1; INSERT INTO t VALUES(108,1); '
         'UPDATE t SET v=500 WHERE id=100; DELETE FROM u WHERE id=1; INSERT INTO plain VALUES(100); '
         'ROLLBACK TO S1; INSERT INTO t VALUES(109,1); COMMIT')
    c.check('rows rolled back on the source are not kept', ids('t'),
            [str(i) for i in (100, 101, 102, 103, 104, 106, 107, 109)])
    step('nested', 'SAVEPOINT a; INSERT INTO t VALUES(110,1); SAVEPOINT b; INSERT INTO t VALUES(111,1); '
         'INSERT INTO plain VALUES(101); ROLLBACK TO b; INSERT INTO t VALUES(112,1); SAVEPOINT b2; '
         'INSERT INTO t VALUES(113,1); ROLLBACK TO b2; COMMIT')
    step('the same name again', 'INSERT INTO t VALUES(114,1); SAVEPOINT s; INSERT INTO plain VALUES(102); '
         'INSERT INTO t VALUES(115,1); ROLLBACK TO s; SAVEPOINT s; INSERT INTO t VALUES(116,1); ROLLBACK TO s; COMMIT')
    step('a temporary table', 'INSERT INTO t VALUES(117,1); SAVEPOINT s; CREATE TEMPORARY TABLE x(id INT); '
         'INSERT INTO t VALUES(118,1); ROLLBACK TO s; COMMIT')
    step('everything rolled back', 'INSERT INTO t VALUES(119,1); SAVEPOINT s; INSERT INTO plain VALUES(103); '
         'INSERT INTO t VALUES(120,1); ROLLBACK TO s; ROLLBACK')
    step('parents', 'INSERT INTO p VALUES(1,1),(2,2),(3,3); INSERT INTO ch VALUES(1,1),(2,2),(3,3); COMMIT')
    step('a cascade that was rolled back', 'DELETE FROM p WHERE id=1; SAVEPOINT s; DELETE FROM p WHERE id=2; '
         'INSERT INTO plain VALUES(104); ROLLBACK TO s; UPDATE p SET v=9 WHERE id=3; COMMIT')
    c.check('only the kept delete cascades', c.sql('target', 'SELECT id FROM cdc_test.ch ORDER BY id'), ['2', '3'])
    c.disable()
    c.stop('target')
    c.sql('source', 'USE cdc_test; START TRANSACTION; INSERT INTO t VALUES(130,1); SAVEPOINT s; '
          'INSERT INTO t VALUES(131,1); INSERT INTO plain VALUES(105); ROLLBACK TO s; COMMIT')
    c.start('target')
    c.enable()
    c.drain('after a restart', TABLES)
    before = c.snapshot('target', TABLES)
    c.sql('source', 'USE cdc_test; START TRANSACTION; INSERT INTO t VALUES(140,1); SAVEPOINT s; '
          'INSERT INTO t VALUES(141,1); SELECT again(150); ROLLBACK TO s; COMMIT')
    c.drain('a savepoint inside a function, nothing left in the log', TABLES)
    before = c.snapshot('target', TABLES)
    c.sql('source', 'USE cdc_test; START TRANSACTION; INSERT INTO t VALUES(160,1); SAVEPOINT s; '
          'INSERT INTO t VALUES(161,1); SELECT again(170); CREATE TEMPORARY TABLE y(id INT); ROLLBACK TO s; COMMIT')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('one name at two places is refused', 'more than once' in values['duckdb_cdc_error'])
    c.check('nothing of that transaction was applied', c.snapshot('target', TABLES), before)


SCENARIOS = {'database': lambda: savepoints(False), 'tables': lambda: savepoints(True)}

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
    (c.ROOT / ('dt-savepoint-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
