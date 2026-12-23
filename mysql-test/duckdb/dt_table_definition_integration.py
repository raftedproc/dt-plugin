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
    c.sql('source', "SET NAMES utf8mb4; ALTER TABLE lat.n ADD COLUMN v VARCHAR(5); INSERT INTO lat.n VALUES(2,x'FE','\u00e9\u20ac')")
    text_arrives('a text column by the latin1 default', '(SELECT id, HEX(b), v FROM lat.n) AS n')


def text_arrives(label, *tables):
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
    c.drain(label)
    for table in tables:
        rows = f'SET NAMES utf8mb4; SELECT * FROM {table} ORDER BY id'
        c.check(f'{label}: {table}', c.sql('target', rows), c.sql('source', rows))


def latinadd():
    prepare('cdc_test.*,lat.*')
    c.sql('source', "SET NAMES utf8mb4; CREATE TABLE lat.o(id INT PRIMARY KEY, v VARCHAR(5) CHARACTER SET utf8mb4) COMMENT '\u00e9'; "
          "ALTER TABLE lat.o ADD COLUMN w VARCHAR(5) DEFAULT '\u00fc', ADD COLUMN x TEXT; INSERT INTO lat.o VALUES(1,'\u044f','\u00e9','\u00df'); "
          "ALTER TABLE lat.o MODIFY w VARCHAR(9) CHARACTER SET utf8mb4; INSERT INTO lat.o VALUES(2,'\u044f','\u044f','\u00df'); "
          "ALTER TABLE lat.o CONVERT TO CHARACTER SET utf8mb4; INSERT INTO lat.o VALUES(3,'\u044f','\u044f','\u044f')")
    text_arrives('columns with several character sets', 'lat.o')


def latintable():
    c.setup()
    existing = "INSERT INTO cdc_test.w VALUES(1,'\u00e9','\u00fc','\u00df')"
    c.sql('source', 'SET NAMES utf8mb4; SET SESSION sql_log_bin=0; CREATE DATABASE lat CHARACTER SET latin1; '
          'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, v VARCHAR(200), c CHAR(9), x TEXT) CHARSET=latin1; ' + existing)
    c.sql('target', 'SET NAMES utf8mb4; CREATE DATABASE lat; '
          'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, v VARCHAR(200), c CHAR(9), x TEXT) ENGINE=DuckDB; ' + existing)
    several = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.stop('target')
    c.COMMANDS['target'] = several + ['--duckdb-cdc-include-tables=cdc_test.*,lat.*']
    c.start('target')
    c.enable()
    c.sql('source', "SET NAMES utf8mb4; UPDATE cdc_test.w SET v=CONCAT(v,'\u20ac'), c=NULL; INSERT INTO cdc_test.w VALUES(2,REPEAT('\u00e9',200),'a','b'); "
          "CREATE TABLE lat.w(id INT PRIMARY KEY, v VARCHAR(20000), x LONGTEXT, e ENUM('\u00e9','b')); "
          "INSERT INTO lat.w VALUES(1,REPEAT('\u00e9',900),REPEAT('\u00f1',1500),'\u00e9'); ALTER TABLE lat.w DROP v; "
          "CREATE TABLE lat.k(id INT PRIMARY KEY, v VARCHAR(20)) CHARSET=cp1251; INSERT INTO lat.k VALUES(1,'\u043f\u0440\u0438'); "
          "CREATE TABLE lat.n LIKE lat.k; INSERT INTO lat.n VALUES(1,'\u043c\u0438\u0440'); RENAME TABLE lat.k TO lat.o, lat.n TO lat.k, lat.o TO lat.n; "
          "INSERT INTO lat.k VALUES(2,'\u044f'); CREATE TABLE lat.z(PRIMARY KEY(id)) AS SELECT * FROM lat.k; "
          "CREATE TABLE lat.j(id INT PRIMARY KEY, v VARCHAR(100)) CHARSET=sjis; INSERT INTO lat.j VALUES(1,'\u65e5\u672c'); "
          "CREATE TABLE lat.u(id INT PRIMARY KEY, v TEXT) CHARSET=utf16; INSERT INTO lat.u VALUES(1,'\U0001f600z')")
    c.sql('source', "SET NAMES utf8mb4; SET sql_mode=''; CREATE TABLE lat.y(id INT PRIMARY KEY, v VARCHAR(9), x TEXT, e TIMESTAMP DEFAULT '2020-01-01' "
          "ON UPDATE NOW()) CHARSET=utf8mb4; INSERT INTO lat.y(id,v,x) VALUES(1,'\u0416','\u0416'),(2,'\u00e9','\u00e9'); "
          "ALTER TABLE lat.y CONVERT TO CHARACTER SET latin2; INSERT INTO lat.y(id,v,x) VALUES(3,'\u00e9','\u00e9'); "
          "ALTER TABLE lat.y MODIFY v VARCHAR(9) CHARACTER SET cp1251; ALTER TABLE lat.y CONVERT TO CHARACTER SET utf8mb4; "
          "INSERT INTO lat.y(id,v) VALUES(4,'\u0416'); CREATE DATABASE IF NOT EXISTS lat CHARACTER SET cp1251; "
          "ALTER TABLE lat.w ADD COLUMN IF NOT EXISTS x TEXT CHARACTER SET cp1251; INSERT INTO lat.w(id,x) VALUES(5,'\u00e9'); "
          "CREATE TABLE lat.g(id INT PRIMARY KEY, v VARCHAR(9)); INSERT INTO lat.g VALUES(1,'\u00e9')")
    tables = ('lat.y', 'lat.g', 'cdc_test.w', 'lat.w', 'lat.k', 'lat.n', 'lat.z', 'lat.j', 'lat.u')
    text_arrives('tables with other character sets', *tables)
    c.stop('target')
    c.start('target')
    c.enable()
    c.sql('source', "SET NAMES utf8mb4; UPDATE cdc_test.w SET x='\u00fc'; DELETE FROM lat.w; UPDATE lat.k SET v='\u044e' WHERE id=1; "
          "RENAME TABLE lat.n TO lat.m; INSERT INTO lat.m VALUES(5,'\u044f')")
    text_arrives('after a restart', 'cdc_test.w', 'lat.w', 'lat.k', 'lat.m')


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


def versioned():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, v INT) '
          'WITH SYSTEM VERSIONING; INSERT INTO h VALUES(1,1),(2,2); '
          'CREATE TABLE x(id INT PRIMARY KEY, b BLOB, UNIQUE(b)); '
          'CREATE TABLE ch(id INT PRIMARY KEY, x INT, '
          'FOREIGN KEY(x) REFERENCES x(id) ON DELETE CASCADE)')
    c.sql('target', 'USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, v INT) ENGINE=DuckDB; '
          'INSERT INTO h VALUES(1,1),(2,2); CREATE TABLE x(id INT PRIMARY KEY, b BLOB) ENGINE=DuckDB; '
          'CREATE TABLE ch(id INT PRIMARY KEY, x INT) ENGINE=DuckDB')
    c.enable()
    c.sql('source', "USE cdc_test; INSERT INTO x VALUES(1,'a'),(2,'b'); INSERT INTO ch VALUES(1,1),(2,2); "
          "UPDATE x SET b='c' WHERE id=1; DELETE FROM x WHERE id=2")
    c.drain('a table with a hidden column', ('t', 'x', 'ch'))
    c.disable()
    c.sql('source', "USE cdc_test; UPDATE x SET b='d' WHERE id=1; ALTER TABLE x ADD COLUMN c INT; "
          "UPDATE x SET b='e', c=1 WHERE id=1")
    c.enable()
    c.drain('a hidden column in changes older than an ALTER', ('t', 'x', 'ch'))
    c.disable()
    c.sql('source', "USE cdc_test; UPDATE x SET b='f' WHERE id=1; SET SESSION sql_log_bin=0; ALTER TABLE x DROP INDEX b")
    c.enable()
    c.drain('a hidden column whose key is gone on the source', ('t', 'x', 'ch'))
    c.sql('source', 'USE cdc_test; UPDATE h SET v=100 WHERE id=1; DELETE FROM h WHERE id=2; INSERT INTO h VALUES(3,3); '
          'INSERT INTO h VALUES(3,3) ON DUPLICATE KEY UPDATE v=4; REPLACE INTO h VALUES(1,5); DELETE HISTORY FROM h')
    c.drain('a table with system versioning', ('t', 'x', 'ch', 'h'))
    c.sql('source', "USE cdc_test; SET system_versioning_alter_history=KEEP; ALTER TABLE h ADD COLUMN w VARCHAR(9) CHARACTER SET latin1 FIRST; "
          "UPDATE h SET w='q'; ALTER TABLE h DROP SYSTEM VERSIONING; INSERT INTO h VALUES('a',7,7); UPDATE h SET v=1; "
          "ALTER TABLE h ADD SYSTEM VERSIONING; INSERT INTO h VALUES('b',8,8); UPDATE h SET v=5; DELETE FROM h WHERE id=1")
    c.drain('versioning switched off and on', ('t', 'x', 'ch', 'h'))
    refused('a parent of cascades with versions', 'ALTER TABLE cdc_test.x ADD SYSTEM VERSIONING; UPDATE cdc_test.x SET c=5',
            'cdc_test.x is WITH SYSTEM VERSIONING and has cascading foreign keys')


def periods():
    period_columns('UPDATE cdc_test.h SET v=100')


def history():
    period_columns('DELETE HISTORY FROM cdc_test.h')


def period_columns(change):
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, '
          's TIMESTAMP(6) GENERATED ALWAYS AS ROW START, e TIMESTAMP(6) GENERATED ALWAYS AS ROW END, v INT, '
          'PERIOD FOR SYSTEM_TIME(s, e)) WITH SYSTEM VERSIONING; INSERT INTO h(id, v) VALUES(1,1); UPDATE h SET v=2')
    c.sql('target', "USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, s TIMESTAMP(6) NULL, e TIMESTAMP(6) NULL, v INT) "
          "ENGINE=DuckDB; INSERT INTO h VALUES(1,NULL,NULL,1)")
    c.enable()
    c.sql('source', change)
    c.sql('source', 'INSERT INTO cdc_test.h(id, v) VALUES(2,2),(3,3); UPDATE cdc_test.h SET v=9 WHERE id=2; DELETE FROM cdc_test.h WHERE id=3; '
          'UPDATE cdc_test.t SET v=v+1')
    c.drain('versioning with its columns on the target')
    rows = "SET time_zone='+00:00'; SELECT id,v,e FROM cdc_test.h WHERE id>1"
    c.check('only the present rows', c.sql('target', rows), c.sql('source', rows))


def dates():
    c.setup()
    definition = 'CREATE TABLE cdc_test.d(id INT PRIMARY KEY, a TIMESTAMP(6) NULL, b TIMESTAMP(6) NULL, n BIGINT, m BIGINT)'
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + definition)
    c.sql('target', definition + ' ENGINE=DuckDB')
    c.enable()
    c.sql('source', "SET time_zone='+00:00'; INSERT INTO cdc_test.d VALUES(1,'2020-01-01','2038-01-19 03:14:07.999999',-1,-1),"
          "(2,NULL,NULL,1,NULL)")
    c.drain('an ordinary table with the last possible date', ('t', 'd'))
    c.disable()
    c.enable()
    c.sql('source', 'DELETE FROM cdc_test.d WHERE id=2')
    c.drain('a table with two dates whose first change is a DELETE', ('t', 'd'))


def order():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.o(id INT PRIMARY KEY, name VARCHAR(9), city VARCHAR(9))')
    c.sql('target', 'CREATE TABLE cdc_test.o(id INT PRIMARY KEY, City VARCHAR(9), Name VARCHAR(9)) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    deadline = time.monotonic() + 30
    read = c.client('target') + ['-e', 'SELECT COUNT(*) FROM _duckdb_cdc.foreign_keys']
    while c.status(allow_error=True)['duckdb_cdc_state'] != 'ERROR' and c.run(read).stdout.strip() != '1':
        if time.monotonic() > deadline:
            raise AssertionError('the columns of the source were not read')
        time.sleep(0.05)
    refused('another order of columns', "INSERT INTO cdc_test.o VALUES(1,'Anna','Oslo')", 'the columns of cdc_test.o have another order')
    c.check('no row was applied', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.o'), ['0'])
    c.disable()
    c.sql('target', 'DROP TABLE cdc_test.o; CREATE TABLE cdc_test.o(ID INT PRIMARY KEY, Name VARCHAR(9), City VARCHAR(9)) ENGINE=DuckDB')
    c.enable()
    c.drain('the same order in another letter case', ('t', 'o'))


def order_behind():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.o(id INT PRIMARY KEY, a INT, b INT)')
    c.sql('target', 'CREATE TABLE cdc_test.o(id INT PRIMARY KEY, b INT, a INT) ENGINE=DuckDB')
    c.sql('source', 'USE cdc_test; INSERT INTO o VALUES(5,5,6); ALTER TABLE o ADD c INT')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('another order and an ALTER before the first start', 'the columns of cdc_test.o have another order' in values['duckdb_cdc_error'])


def several():
    c.setup()
    c.sql('source', 'USE cdc_test; ' + '; '.join(f'CREATE TABLE s{i}(id INT PRIMARY KEY, v INT)' for i in range(6)))
    c.enable()
    tables = ('t', 's0', 's1', 's2', 's3', 's4', 's5')
    for change in ('ALTER TABLE s0 ADD COLUMN w INT DEFAULT 3', 'RENAME TABLE s1 TO x, s2 TO s1, x TO s2',
                   'DROP TABLE s3; CREATE TABLE s3(id INT PRIMARY KEY, a VARCHAR(5), v INT)', 'TRUNCATE TABLE s4',
                   'ALTER TABLE s1 DROP COLUMN v', 'RENAME TABLE s5 TO y, s0 TO s5, y TO s0'):
        fill = '; '.join(f'REPLACE INTO s{i}(id) SELECT seq FROM seq_1_to_20' for i in range(6))
        c.sql('source', f'USE cdc_test; {fill}; {change}; {fill}; DELETE FROM s5 WHERE id<5')
        c.drain('rows of every table around ' + change, tables)


NAMED = ("SELECT TABLE_NAME,COLUMN_NAME,COLUMN_TYPE,COLUMN_KEY FROM information_schema.COLUMNS "
         "WHERE TABLE_SCHEMA='cdc_test' AND TABLE_NAME IN ('n','m') ORDER BY 1,ORDINAL_POSITION")


def names():
    c.setup()
    parent = '`\u043a\u043b\u044e\u0447 #1` INT PRIMARY KEY, v INT'
    child = 'id INT PRIMARY KEY, `\u0440\u043e\u0434."a"` INT, `\u0438 b` INT'
    keys = (', FOREIGN KEY(`\u0440\u043e\u0434."a"`) REFERENCES p(`\u043a\u043b\u044e\u0447 #1`) ON DELETE CASCADE ON UPDATE CASCADE, '
            'FOREIGN KEY(`\u0438 b`) REFERENCES p(`\u043a\u043b\u044e\u0447 #1`) ON DELETE SET NULL')
    rows = '; INSERT INTO p VALUES(1,1),(2,2),(3,3),(4,4); INSERT INTO f VALUES(1,1,2),(2,2,3),(3,3,1),(4,4,4)'
    c.sql('source', 'SET NAMES utf8mb4; SET SESSION sql_log_bin=0; USE cdc_test; CREATE TABLE p(' + parent +
          '); CREATE TABLE f(' + child + keys + ')' + rows)
    c.sql('target', 'SET NAMES utf8mb4; USE cdc_test; CREATE TABLE p(' + parent + ') ENGINE=DuckDB; CREATE TABLE f(' + child +
          ') ENGINE=DuckDB' + rows)
    c.enable()
    c.sql('source', 'SET NAMES utf8mb4; USE cdc_test; DELETE FROM p WHERE `\u043a\u043b\u044e\u0447 #1`=1')
    c.ORDER_BY['p'] = 'v'
    c.drain('cascades over keys with names outside ASCII', ('t', 'p', 'f'))
    c.check('both actions ran', c.sql('target', 'SELECT * FROM cdc_test.f ORDER BY id'), ['2\t2\t3', '3\t3\tNULL', '4\t4\t4'])
    c.sql('source', 'SET NAMES utf8mb4; USE cdc_test; CREATE TABLE n(`\u2116` INT, `\u0418\u043c\u044f` VARCHAR(9), `a.b/c#d` INT, id INT, '
          'PRIMARY KEY(`\u2116`), KEY `k.\u0438`(`a.b/c#d`)); '
          "INSERT INTO n VALUES(1,'a',1,1),(2,'b',2,2); ALTER TABLE n ADD COLUMN `\u0446\u0435\u043d\u0430 #1` DECIMAL(5,2) DEFAULT 1.5; "
          "INSERT INTO n VALUES(3,'c',3,3,3); UPDATE n SET `\u0418\u043c\u044f`='d',`a.b/c#d`=9 WHERE `\u2116`=1; "
          'ALTER TABLE n DROP COLUMN `a.b/c#d`; DELETE FROM n WHERE `\u2116`=2; '
          'ALTER TABLE n ADD COLUMN \u0433\u043e\u0440\u043e\u0434 CHAR(5); UPDATE n SET \u0433\u043e\u0440\u043e\u0434=\'x\' WHERE id=3')
    c.drain('columns with names outside ASCII', ('t', 'n'))
    named = 'SET NAMES utf8mb4; ' + NAMED
    c.check('their definitions', c.sql('target', named), c.sql('source', named))
    c.check('the names arrived', '\u0418\u043c\u044f' in ' '.join(c.sql('target', named)))
    result = c.run(c.client('source') + ['--default-character-set=latin1', '-e', 'CREATE TABLE cdc_test.m(id INT PRIMARY KEY, `\u00e9` INT)'])
    c.check('a client without UTF-8', result.returncode, 0)
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(95,95)')
    c.drain('its table')
    c.check('the name is right', c.sql('target', named), c.sql('source', named))


def bigint():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.k(id INT PRIMARY KEY, v INT, b BIGINT)')
    c.sql('target', 'CREATE TABLE cdc_test.k(id INT PRIMARY KEY, v INT) ENGINE=DuckDB')
    c.enable()
    refused('a column missing on the target', 'INSERT INTO cdc_test.k VALUES(1,1,1)',
            'cdc_test.k has 3 columns on the source and 2 on the target')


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


SCENARIOS = {'periods': periods, 'history': history, 'dates': dates, 'bigint': bigint, 'order': order, 'order_behind': order_behind, 'names': names, 'several': several, 'away': away, 'versioned': versioned, 'collations': collations, 'latin': latin, 'latintable': latintable, 'latinadd': latinadd, 'unseen': unseen}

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
