import json
import os
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c


def stopped(label, message):
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': ' + values['duckdb_cdc_error'], message in values['duckdb_cdc_error'])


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


def big():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(1000))')
    c.sql('target', 'CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(1000)) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
    c.enable()
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,REPEAT('x',1000) FROM seq_1_to_3000; UPDATE b SET v=REPEAT('y',1000) WHERE id%2=0; DELETE FROM b WHERE id%3=0")
    c.drain('a statement larger than max_allowed_packet', ('t', 'b'))


def sequence():
    c.setup()
    several_databases()
    c.enable()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE SEQUENCE cdc_test.s; SET SESSION sql_log_bin=1; '
          'INSERT INTO cdc_test.t VALUES(NEXTVAL(cdc_test.s)+100,1)')
    c.drain('a sequence that the log does not create')
    c.sql('source', 'USE cdc_test; CREATE SEQUENCE q; CREATE TABLE w(id INT PRIMARY KEY, v INT DEFAULT NEXTVAL(q)); INSERT INTO w(id) VALUES(1),(2); '
          'DO SETVAL(q,50); ALTER SEQUENCE q INCREMENT 5; RENAME TABLE u TO u2, q TO q2, s TO s2; INSERT INTO t VALUES(NEXTVAL(q2)+200,1); '
          'CREATE OR REPLACE SEQUENCE q2; DO NEXTVAL(q2); DROP TABLE q2, u2; DROP SEQUENCE s2')
    c.drain('sequences created, renamed and dropped', ('t', 'w'))
    c.check('the tables of the source', c.sql('target', 'SHOW TABLES FROM cdc_test'), ['t', 'w'])


def compressed():
    c.setup()
    c.sql('source', "SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.z(id INT PRIMARY KEY, v VARCHAR(300) COMPRESSED, w TEXT COMPRESSED) CHARSET=latin1")
    c.sql('target', "CREATE TABLE cdc_test.z(id INT PRIMARY KEY, v VARCHAR(300), w TEXT) ENGINE=DuckDB")
    c.enable()
    rows = "(1,REPEAT('abc',60),REPEAT('\u00e9',300)),(2,'',''),(3,NULL,NULL),(4,'\u00e9','\u00fc')"
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; INSERT INTO z VALUES" + rows + "; UPDATE z SET w=REPEAT('z',5000) WHERE id=4; DELETE FROM z WHERE id=2; "
          "ALTER TABLE z MODIFY v VARCHAR(300); INSERT INTO z VALUES(9,REPEAT('x',250),'q'); "
          "CREATE TABLE y(id INT PRIMARY KEY, v VARCHAR(300) COMPRESSED, b BLOB COMPRESSED); INSERT INTO y VALUES" + rows)
    c.drain('compressed columns', ('t', 'z', 'y'))


def lost():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.i(id INT PRIMARY KEY, v VARCHAR(200)) ENGINE=MyISAM; '
          'SET GLOBAL binlog_stmt_cache_size=4096; SET GLOBAL max_binlog_stmt_cache_size=4096')
    c.enable()
    result = c.run(c.client('source') + ['-e', "USE cdc_test; INSERT INTO i SELECT seq,REPEAT('y',200) FROM seq_1_to_200"])
    c.check('the source cannot log the statement', 'max_binlog_stmt_cache_size' in result.stderr)
    stopped('a report of lost changes', 'lost changes; take a new snapshot')


def shortname():
    c.setup()
    c.stop('target')
def recoded():
    c.setup()
    c.sql('source', "SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.e(id INT PRIMARY KEY, a TEXT, b VARCHAR(20)) COLLATE utf8mb4_general_ci")
    c.sql('target', 'CREATE TABLE cdc_test.e(id INT PRIMARY KEY, a TEXT, b VARCHAR(20)) ENGINE=DuckDB COLLATE utf8mb4_general_ci')
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; INSERT INTO e VALUES(1,'é','я'); ALTER TABLE e CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_bin; "
          "ALTER TABLE e MODIFY b VARCHAR(40), MODIFY a MEDIUMTEXT; INSERT INTO e VALUES(2,'é','я')")
    c.enable()
    c.drain('text that stays UTF-8 before the first start', ('t', 'e'))


def recoded_from_ucs2():
    recoded_from_latin1('ucs2', '\u0416')


def recoded_from_latin1(charset='latin1', letter='\u00e9'):
    c.setup()
    c.sql('source', f"SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.e(id INT PRIMARY KEY, b VARCHAR(20)) CHARSET={charset}")
    c.sql('target', 'CREATE TABLE cdc_test.e(id INT PRIMARY KEY, b VARCHAR(20)) ENGINE=DuckDB')
    c.sql('source', f"SET NAMES utf8mb4; USE cdc_test; INSERT INTO e VALUES(1,'{letter}'); ALTER TABLE e CONVERT TO CHARACTER SET utf8mb4")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped(charset + ' text before the first start', 'is not in the character set')


    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-source-file=')]
    c.COMMANDS['target'].append('--duckdb-cdc-source-file=abcd.000001')
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped('a short name of the binary log', 'shorter than 12 characters')


def comments():
    c.setup()
    c.enable()
    result = c.run(c.client('source') + ['--comments', '-e', 'ALTER TABLE cdc_test.t /* a note */ ADD COLUMN b INT -- another\n; INSERT INTO cdc_test.t VALUES(12,1,2)'])
    c.check('the source runs DDL with comments', result.returncode, 0)
    c.drain('DDL with comments', ('t',))


def reset_alike():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.r(id INT PRIMARY KEY)')
    c.sql('target', 'CREATE TABLE cdc_test.r(id INT PRIMARY KEY) ENGINE=DuckDB')
    c.sql('source', 'RESET MASTER')
    c.stop('target')
    head = c.sql('source', 'SHOW MASTER STATUS')[0].split('\t')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith(('--duckdb-cdc-source-file=', '--duckdb-cdc-source-position='))]
    c.COMMANDS['target'] += ['--duckdb-cdc-source-file=' + head[0], '--duckdb-cdc-source-position=' + head[1]]
    c.start('target')
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.r VALUES(1)')
    deadline = time.monotonic() + 60
    while c.sql('target', 'SELECT id FROM cdc_test.r') != ['1'] or c.status()['duckdb_cdc_received'] != c.status()['duckdb_cdc_applied']:
        if time.monotonic() > deadline:
            raise TimeoutError('a row before the reset')
        time.sleep(0.1)
    c.stop('target')
    c.stop('source')
    c.start('source')
    c.sql('source', 'RESET MASTER')
    c.sql('source', 'INSERT INTO cdc_test.r VALUES(2)')
    c.sql('source', 'INSERT INTO cdc_test.r VALUES(3)')
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped('RESET MASTER, and the new log fits the old position', 'anew (RESET MASTER)')


def reset():
    c.setup()
    c.enable()
    c.sql('source', 'FLUSH BINARY LOGS; INSERT INTO cdc_test.t VALUES(50,50); FLUSH BINARY LOGS; INSERT INTO cdc_test.t VALUES(51,51)')
    c.drain('new files of the log')
    c.disable()
    time.sleep(1.1)
    rows = '; '.join(f'INSERT INTO cdc_test.t VALUES({i},{i})' for i in range(100, 400))
    c.sql('source', 'RESET MASTER; FLUSH BINARY LOGS; FLUSH BINARY LOGS; ' + rows)
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped('RESET MASTER, and the new log is longer', 'take a new snapshot')
    c.check('nothing of it was applied', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.t WHERE id>=100'), ['0'])


SCENARIOS = {'reset': reset, 'one_database': one_database, 'tables': tables, 'memory': memory, 'big': big, 'sequence': sequence, 'compressed': compressed,
             'lost': lost, 'shortname': shortname}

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
