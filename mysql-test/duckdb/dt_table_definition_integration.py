import json
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c

COLLATIONS = ("SELECT CONCAT(TABLE_SCHEMA,'.',TABLE_NAME,' ',TABLE_COLLATION) FROM information_schema.TABLES "
              "WHERE TABLE_SCHEMA IN ('plain','exact') ORDER BY 1")


def prepare(tables, granted=True):
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE DATABASE plain CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; '
          'CREATE DATABASE exact CHARACTER SET utf8mb4 COLLATE utf8mb4_bin; CREATE DATABASE lat CHARACTER SET latin1')
    c.sql('target', 'CREATE DATABASE plain COLLATE utf8mb4_general_ci; CREATE DATABASE exact COLLATE utf8mb4_general_ci; '
          'CREATE DATABASE lat')
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'] += ['--duckdb-cdc-include-tables=' + tables] + ([] if granted else ['--duckdb-cdc-cascades=OFF'])
    c.start('target')
    if not granted:
        c.sql('source', "SET SESSION sql_log_bin=0; REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')


def refused(label, statement, message):
    c.sql('source', statement)
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label, message in values['duckdb_cdc_error'])


def collations():
    prepare('cdc_test.*,plain.*,exact.*')
    c.sql('source', "CREATE TABLE plain.a(id INT PRIMARY KEY, v VARCHAR(9)); "
          "USE plain; CREATE TABLE exact.b(id INT PRIMARY KEY, v VARCHAR(9)); INSERT INTO exact.b VALUES(1,'x'),(2,'X'); "
          "CREATE TABLE c(id INT PRIMARY KEY, v TEXT) DEFAULT CHARSET=utf8mb4; "
          "CREATE TABLE d(id INT PRIMARY KEY, v TEXT) COLLATE utf8mb4_bin; "
          "SET SESSION character_set_collations='utf8mb4=utf8mb4_danish_ci'; "
          "CREATE TABLE e(id INT PRIMARY KEY, v TEXT) CHARSET=utf8mb4; CREATE TABLE f(id INT PRIMARY KEY, v TEXT); "
          "CREATE TABLE exact.g(id INT PRIMARY KEY); ALTER TABLE exact.g ADD COLUMN v VARCHAR(5); "
          "INSERT INTO exact.g VALUES(1,'y'),(2,'Y'); INSERT INTO cdc_test.t VALUES(90,90)")
    c.drain('tables with every way to name a collation')
    c.check('collations as on the source', c.sql('target', COLLATIONS), c.sql('source', COLLATIONS))
    for table in ('exact.b', 'exact.g'):
        c.check(table + ' compares like the source', c.sql('target', 'SELECT COUNT(DISTINCT v) FROM ' + table), ['2'])
    c.sql('source', 'ALTER TABLE exact.b ADD COLUMN w VARCHAR(9); INSERT INTO cdc_test.t VALUES(91,91)')
    c.drain('a text column added to a table with text')
    c.check('the table keeps its collation', c.sql('target', COLLATIONS), c.sql('source', COLLATIONS))


def latin():
    prepare('cdc_test.*,lat.*')
    c.sql('source', 'CREATE TABLE lat.n(id INT PRIMARY KEY, b VARBINARY(5)); INSERT INTO lat.n VALUES(1,x\'FF\'); '
          'CREATE TABLE lat.u(id INT PRIMARY KEY, v VARCHAR(5)) CHARSET=utf8mb4; INSERT INTO lat.u VALUES(1,\'\u00e9\'); '
          'CREATE TABLE lat.o(id INT PRIMARY KEY, v VARCHAR(5) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin, '
          'w TEXT CHARSET utf8mb4); INSERT INTO lat.o VALUES(1,\'\u00e9\',\'\u00df\'); '
          'ALTER TABLE lat.o ADD COLUMN x CHAR(3) CHARACTER SET utf8mb4 DEFAULT \'z\'; '
          'ALTER TABLE lat.u ADD COLUMN w VARCHAR(5) DEFAULT \'y\'; '
          'CREATE TABLE lat.q(id INT PRIMARY KEY) CHARSET=utf8mb4; ALTER TABLE lat.q ADD COLUMN w VARCHAR(5); '
          'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('tables without text and tables with their own character set in a latin1 database')
    columns = ("SELECT TABLE_NAME,COLUMN_NAME,COLLATION_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='lat' "
               "AND COLLATION_NAME IS NOT NULL ORDER BY 1,2")
    c.check('their collations', c.sql('target', columns), c.sql('source', columns))
    c.check('their text', c.sql('target', 'SELECT * FROM lat.o; SELECT * FROM lat.u'),
            c.sql('source', 'SELECT * FROM lat.o; SELECT * FROM lat.u'))
    c.check('their rows', c.sql('target', 'SELECT id,HEX(b) FROM lat.n; SELECT id,v FROM lat.u'),
            c.sql('source', 'SELECT id,HEX(b) FROM lat.n; SELECT id,v FROM lat.u'))
    refused('a text column by the latin1 default', 'ALTER TABLE lat.n ADD COLUMN v VARCHAR(5)', 'latin1_swedish_ci')


def latinadd():
    prepare('cdc_test.*,lat.*')
    c.sql('source', 'CREATE TABLE lat.o(id INT PRIMARY KEY, v VARCHAR(5) CHARACTER SET utf8mb4)')
    refused('the default of the table is still latin1', 'ALTER TABLE lat.o ADD COLUMN w VARCHAR(5)', 'latin1_swedish_ci')


def latintable():
    prepare('cdc_test.*,lat.*')
    refused('text in a latin1 database', 'CREATE TABLE lat.w(id INT PRIMARY KEY, v VARCHAR(5))', 'latin1_swedish_ci')
    c.check('no table was created', c.sql('target', "SHOW TABLES FROM lat"), [])


def unseen():
    prepare('cdc_test.*,plain.*', granted=False)
    refused('an unknown default collation', 'CREATE TABLE plain.a(id INT PRIMARY KEY, v VARCHAR(9))',
            'does not see the default collation of database plain')
    c.disable()
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON plain.* TO 'cdc'@'127.0.0.1'")
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('after the grant')
    c.check('the collation of the source', c.sql('target', COLLATIONS), c.sql('source', COLLATIONS))


def away():
    prepare('cdc_test.*,plain.*')
    c.wait_state('RUNNING')
    held = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    held.stdin.write('LOCK TABLES _duckdb_cdc.checkpoints WRITE; SELECT 1;\n')
    held.stdin.flush()
    held.stdout.readline()
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1; CREATE TABLE plain.a(id INT PRIMARY KEY, v VARCHAR(9))')
    while c.status()['duckdb_cdc_received_position'] != c.source_head()[1]:
        time.sleep(0.05)
    c.stop('source')
    held.kill()
    held.wait()
    deadline = time.monotonic() + 30
    while c.status(allow_error=True)['duckdb_cdc_apply_stage'] != 'LOCK_WAIT':
        if time.monotonic() > deadline:
            raise AssertionError('the applier does not wait for the source')
        time.sleep(0.1)
    c.start('source')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('a CREATE TABLE applied after the source came back', timeout=60)
    c.check('its collation', c.sql('target', COLLATIONS), c.sql('source', COLLATIONS))


SCENARIOS = {'away': away, 'collations': collations, 'latin': latin, 'latintable': latintable, 'latinadd': latinadd, 'unseen': unseen}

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
    (c.ROOT / ('dt-table-definition-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
