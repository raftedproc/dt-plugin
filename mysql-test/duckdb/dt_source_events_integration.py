import json
import subprocess
import sys
import traceback

import cdc_plugin_integration as c


def columns(node):
    return c.sql(node, "SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='cdc_test' "
                 "AND TABLE_NAME='t' ORDER BY ORDINAL_POSITION")


def several_databases():
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'].append('--duckdb-cdc-include-tables=cdc_test.*')
    c.start('target')


def alter(selected):
    c.setup()
    if selected:
        several_databases()
    c.enable()
    c.sql('source', 'SET binlog_alter_two_phase=ON; USE cdc_test; ALTER TABLE t ADD COLUMN a INT DEFAULT 5; '
          'INSERT INTO t VALUES(10,1,2)')
    c.drain('an ALTER in two phases')
    result = c.run(c.client('source') + ['-e', 'SET binlog_alter_two_phase=ON; UPDATE cdc_test.t SET v=1; '
                                         'ALTER TABLE cdc_test.t ADD UNIQUE KEY(v), ALGORITHM=COPY'])
    c.check('the source refuses an ALTER', 'Duplicate entry' in result.stderr)
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(11,1,2)')
    c.drain('a failed ALTER in two phases')
    commented = ('/* \u00e9 */ ALTER TABLE cdc_test.t /* one */ ADD COLUMN b INT -- two\n; '
                 '# three\nALTER TABLE cdc_test.t ADD COLUMN d INT')
    result = c.run(c.client('source') + ['--comments', '-e', commented])
    c.check('ALTER with comments', result.returncode, 0)
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(12,1,2,3,4)')
    c.drain('ALTER with comments applied')
    c.check('columns', columns('target'), columns('source'))


def one_database():
    alter(False)


def tables():
    alter(True)


def memory():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE DATABASE other; CREATE TABLE other.m(id INT PRIMARY KEY) '
          'ENGINE=MEMORY; CREATE TABLE cdc_test.m(id INT PRIMARY KEY) ENGINE=MEMORY')
    c.sql('target', 'CREATE TABLE cdc_test.m(id INT PRIMARY KEY) ENGINE=DuckDB')
    several_databases()
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.m VALUES(1); INSERT INTO other.m VALUES(1)')
    c.drain('rows of a MEMORY table', ('t', 'm'))
    c.stop('source')
    c.start('source')
    c.sql('source', 'SELECT * FROM other.m; INSERT INTO cdc_test.m VALUES(2); INSERT INTO cdc_test.t VALUES(10,1)')
    c.drain('a MEMORY table after a restart of the source', ('t', 'm'), timeout=60)
    c.check('its rows', c.sql('target', 'SELECT id FROM cdc_test.m'), ['2'])


SCENARIOS = {'one_database': one_database, 'tables': tables, 'memory': memory}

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
    (c.ROOT / ('dt-source-events-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
