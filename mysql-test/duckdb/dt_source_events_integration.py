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


def warned(message):
    c.check('the log warns once: ' + message, (c.ROOT / 'target.err').read_text().count(message), 1)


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


def wide():
    c.setup()
    c.enable()
    names = ', '.join(f'c{i} INT' for i in range(40))
    c.sql('source', f'USE cdc_test; CREATE TABLE f(id INT PRIMARY KEY, {names}); INSERT INTO f(id,c1) VALUES(1,1); INSERT INTO f(id) VALUES(2),(3); '
          'UPDATE f SET c39=5 WHERE id=2; UPDATE f SET c39=NULL,c1=NULL; DELETE FROM f WHERE id=1; BEGIN; INSERT INTO f(id) VALUES(4); '
          'DELETE FROM f WHERE id=3; COMMIT')
    c.drain('rows with fewer bytes than columns', ('t', 'f'))


def wide_latin1():
    c.setup()
    c.enable()
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; CREATE TABLE f(id INT PRIMARY KEY, k VARCHAR(100) NOT NULL DEFAULT '\u00e9', " +
          ', '.join(f'c{i} VARCHAR(500)' for i in range(40)) + ") CHARSET=latin1; INSERT INTO f(id,c1,c39) VALUES(1,REPEAT('\u00e9',500),'x'); UPDATE f SET c2='\u00fc'; "
          "ALTER TABLE f MODIFY c3 VARCHAR(600), ADD d VARCHAR(100); INSERT INTO f(id,k,c3) VALUES(2,'q',REPEAT('\u00fc',600))")
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; CREATE TABLE e(id INT PRIMARY KEY, e ENUM('\u0435','\u0451') CHARACTER SET cp1251, s SET('u','\u00fc') CHARACTER SET latin1); "
          "INSERT INTO e VALUES(1,'\u0451','\u00fc'),(2,'\u0435','u')")
    c.drain('a row that is longer in UTF-8, and members that differ in an accent', ('t', 'f', 'e'))


def engines():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); CREATE TABLE m(id INT PRIMARY KEY) ENGINE=MyISAM; '
          'INSERT INTO p VALUES(1),(2),(3),(4)')
    c.drain('parents', ('t', 'p', 'm'))
    c.sql('source', 'USE cdc_test; CREATE TABLE k(id INT PRIMARY KEY, p INT, CONSTRAINT a FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); '
          'INSERT INTO k VALUES(1,1),(2,2),(3,3); BEGIN; INSERT INTO m VALUES(1); DELETE FROM p WHERE id=1; COMMIT; '
          'ALTER TABLE k ADD CONSTRAINT a FOREIGN KEY IF NOT EXISTS (id) REFERENCES m(id) ON DELETE CASCADE; '
          'SET default_storage_engine=MyISAM; CREATE TABLE l(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); '
          'INSERT INTO l VALUES(1,2); DELETE FROM p WHERE id=2; ALTER TABLE l ENGINE=InnoDB; '
          'SET foreign_key_checks=0; CREATE TABLE n(id INT PRIMARY KEY, q INT, FOREIGN KEY(q) REFERENCES q(id) ON DELETE CASCADE) ENGINE=InnoDB; '
          'CREATE TABLE q(id INT PRIMARY KEY) PARTITION BY HASH(id) PARTITIONS 2; INSERT INTO q VALUES(1); INSERT INTO n VALUES(1,1); DELETE FROM q')
    c.drain('foreign keys that only InnoDB follows', ('t', 'p', 'm', 'k', 'l', 'n', 'q'))


def old_times():
    c.setup()
    c.sql('source', 'SET GLOBAL mysql56_temporal_format=0')
    c.enable()
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; CREATE TABLE o(id INT PRIMARY KEY, a DATETIME, b DATETIME(3), d TIME, e TIME(6), "
          "f TIMESTAMP NULL, g TIMESTAMP(4) NULL, s VARCHAR(9)) CHARSET=latin1; INSERT INTO o VALUES(1,'2024-02-03 04:05:06','2024-02-03 04:05:06.123',"
          "'-11:12:13','10:11:12.123456','2024-01-01 01:02:03','2024-01-01 01:02:03.1234','é'),(2,NULL,NULL,NULL,NULL,NULL,NULL,NULL); "
          "UPDATE o SET s='ü' WHERE id=1; CREATE TABLE p(id INT PRIMARY KEY, a DATETIME, f TIMESTAMP(2) NOT NULL DEFAULT NOW(2)); "
          "CREATE TABLE k(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE); "
          "INSERT INTO p(id,a) VALUES(1,NOW()),(2,NULL); INSERT INTO k VALUES(1,1),(2,2); DELETE FROM p WHERE id=1; UPDATE p SET id=9")
    c.drain('dates and times in the format of an upgraded server', ('t', 'o', 'p', 'k'))


def partial():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE i(id INT PRIMARY KEY, a INT, s VARCHAR(9)) CHARSET=latin1; INSERT INTO i VALUES(1,1,'x')")
    c.drain('whole rows', ('t', 'i'))
    c.sql('source', 'SET SESSION binlog_row_image=MINIMAL; UPDATE cdc_test.i SET a=7')
    stopped('a row without all columns', 'other than FULL')
    c.check('the row is as it was', c.sql('target', 'SELECT * FROM cdc_test.i'), ['1\t1\tx'])


def stored():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE g(id INT PRIMARY KEY, a DATETIME, y INT AS (YEAR(a)) STORED); INSERT INTO g(id,a) VALUES(1,'2024-01-01')")
    c.sql('source', "USE cdc_test; CREATE TABLE s(id INT PRIMARY KEY, d TIMESTAMP NULL, "
          "live INT AS (IF(d IS NULL,1,NULL)) STORED, q DECIMAL(30,20) AS (id/3) STORED); INSERT INTO s(id) VALUES(1),(2); UPDATE s SET d=NOW() WHERE id=1")
    c.sql('source', "INSERT INTO cdc_test.s(id) VALUES(5)")
    c.drain('stored columns that every session computes alike', ('t', 'g', 's'))
    c.sql('source', "USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, a TIMESTAMP NULL, v INT AS (HOUR(a)) VIRTUAL, w INT AS (v+1) STORED, "
          "s VARCHAR(20), y DATE AS (CAST(s AS DATE)) STORED); INSERT INTO h(id,a,s) VALUES(1,'2024-01-02 01:30:00','2024-02-03')")
    c.sql('source', "INSERT INTO cdc_test.h(id,a) VALUES(2,'2024-01-02 01:30:00')")
    c.drain('a stored column that depends on the time zone, and the same one on both servers', ('t', 'h'))
    warned('the stored column w of cdc_test.h depends on the time zone')
    c.sql('source', "SET GLOBAL time_zone='+09:00'")
    c.sql('source', 'USE cdc_test; ALTER TABLE h ADD k INT; INSERT INTO h(id,a) VALUES(3,NOW())')
    stopped('another time zone on the source', 'the global time_zone is +09:00 on the source')


def date_modes():
    c.setup()
    c.enable()
    c.sql('source', "SET GLOBAL sql_mode='STRICT_TRANS_TABLES,NO_ZERO_DATE'")
    c.sql('source', "USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, s VARCHAR(20), y DATE AS (CAST(s AS DATE)) STORED); INSERT INTO h(id,s) VALUES(1,'2024-02-03')")
    stopped('another sql_mode on the source', 'has NO_ZERO_DATE')


def other_bytes():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE b(id INT PRIMARY KEY, u VARCHAR(50), n INT AS (CHAR_LENGTH(u)) STORED) CHARSET=latin1; "
          "INSERT INTO b(id,u) VALUES(1,CONVERT(x'636166C3A9' USING utf8mb4)); CREATE TABLE d(id INT PRIMARY KEY) CHARSET=binary; "
          "ALTER TABLE d ADD c VARCHAR(10); INSERT INTO d VALUES(1,'a'),(2,x'FF41'); UPDATE d SET c=x'FE' WHERE id=1")
    c.sql('source', "USE cdc_test; CREATE TABLE e(id INT PRIMARY KEY, u VARCHAR(50)) CHARSET=latin1; INSERT INTO e SELECT id,u FROM b; "
          "ALTER TABLE e CONVERT TO CHARACTER SET utf8mb4, ADD h CHAR(32) AS (MD5(u)) VIRTUAL")
    c.drain('letters of latin1 and a table with CHARSET=binary', ('t', 'b', 'e'))
    c.check('its bytes', c.sql('target', 'SELECT id,HEX(c) FROM cdc_test.d ORDER BY id'), c.sql('source', 'SELECT id,HEX(c) FROM cdc_test.d ORDER BY id'))
    c.sql('source', 'ALTER TABLE cdc_test.b ADD h CHAR(32) AS (MD5(u)) VIRTUAL')
    stopped('a generated column over the bytes of latin1 text', 'the generated column h')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped('the same after OFF and ON', 'the generated column h')


def alike():
    c.setup()
    c.enable()
    c.sql('source', "SET NAMES utf8mb4; USE cdc_test; CREATE TABLE l(id INT, c VARCHAR(10), PRIMARY KEY(id,c)) CHARSET=cp1251 PARTITION BY LIST COLUMNS(c)"
          "(PARTITION a VALUES IN('е'), PARTITION b VALUES IN('ё')); INSERT INTO l VALUES(1,'е'),(2,'ё'); ALTER TABLE l DROP PARTITION a")
    stopped('a partition by letters that UTF-8 compares in another way', 'not known which rows were in them')


def zones():
    os.environ['TZ'] = 'Europe/Berlin'
    c.setup()
    c.stop('target')
    os.environ['TZ'] = 'UTC'
    c.start('target')
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE a(id INT, s TIMESTAMP NOT NULL, PRIMARY KEY(id,s)) PARTITION BY RANGE(UNIX_TIMESTAMP(s))"
          "(PARTITION p VALUES LESS THAN(UNIX_TIMESTAMP('2024-01-10 00:00:00')), PARTITION q VALUES LESS THAN(UNIX_TIMESTAMP('2024-07-10 00:00:00')), "
          "PARTITION r VALUES LESS THAN MAXVALUE); INSERT INTO a VALUES(1,'2024-01-09 23:30:00'),(2,'2024-01-10 00:30:00'),(3,'2024-07-09 23:30:00'),"
          "(4,'2024-07-10 00:30:00'),(5,'2024-07-10 02:30:00'); ALTER TABLE a DROP PARTITION p; ALTER TABLE a DROP PARTITION q")
    c.drain('partitions by time and servers in two time zones', ('t',))
    c.check('the same rows stay', c.sql('target', 'SELECT id FROM cdc_test.a ORDER BY id'), c.sql('source', 'SELECT id FROM cdc_test.a ORDER BY id'))


def precision():
    c.setup()
    c.enable()
    c.sql('source', 'SET GLOBAL div_precision_increment=15')
    c.sql('source', 'USE cdc_test; CREATE TABLE q(id INT PRIMARY KEY, x DECIMAL(30,20) AS (id/7) STORED); INSERT INTO q(id) VALUES(2)')
    c.sql('source', "USE cdc_test; CREATE TABLE d(id INT PRIMARY KEY, s VARCHAR(9) DEFAULT 'a/b'); INSERT INTO d(id) VALUES(1)")
    c.drain('another precision of quotients', ('t', 'd'))
    warned('div_precision_increment=15')


def hidden():
    c.setup()
    c.enable()
    c.sql('source', "SET GLOBAL time_zone='+09:00'")
    c.sql('source', "USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); INSERT INTO p VALUES(1),(2); CREATE TABLE k(id INT PRIMARY KEY, p INT, "
          "FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); INSERT INTO k VALUES(1,1),(2,2); CREATE TABLE h(id INT PRIMARY KEY, a TIMESTAMP NULL, "
          "w INT AS (HOUR(a)) STORED); BEGIN; DELETE FROM p WHERE id=1; INSERT INTO h(id,a) VALUES(1,'2024-01-02 01:30:00'); COMMIT")
    stopped('a stored column next to a cascade', 'the stored column w')


def copied():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); INSERT INTO p VALUES(1),(2); CREATE TABLE k(id INT PRIMARY KEY, p INT, "
          "CONSTRAINT a FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); INSERT INTO k VALUES(1,1),(2,2); "
          "CREATE TABLE n(id INT PRIMARY KEY, p INT, CONSTRAINT b FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE) ENGINE=InnoDB; "
          "ALTER TABLE n ENGINE=InnoDB; INSERT INTO n SELECT * FROM k; RENAME TABLE k TO o, n TO k; DROP TABLE o; DELETE FROM p WHERE id=1; "
          "CREATE TABLE d(id INT PRIMARY KEY, s ENUM('new','paid') NOT NULL, d DATETIME, x DATE AS (IF(s='paid',DATE(d),NULL)) STORED); "
          "INSERT INTO d(id,s,d) VALUES(1,'paid','2024-01-02 03:04:05'),(2,'new','2024-01-02 03:04:05'); "
          "CREATE TABLE r(id INT PRIMARY KEY, b INT); ALTER TABLE r ADD COLUMN IF NOT EXISTS b INT COMMENT 'not the PRIMARY KEY'; INSERT INTO r VALUES(1,1),(2,1)")
    c.drain('a table that is rebuilt through a copy', ('t', 'p', 'k', 'd', 'r'))


def converted():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); INSERT INTO p VALUES(1),(2); SET default_storage_engine=MyISAM; '
          'CREATE TABLE l(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE)')
    c.drain('an empty table that does not follow its key', ('t', 'p', 'l'))
    c.sql('source', 'USE cdc_test; ALTER TABLE l ENGINE=InnoDB; INSERT INTO l VALUES(1,2); DELETE FROM p WHERE id=2; '
          'CREATE TABLE k(id INT PRIMARY KEY, p INT, CONSTRAINT a FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); INSERT INTO k VALUES(1,1); '
          'ALTER TABLE k ENGINE=InnoDB; RENAME TABLE k TO m; DELETE FROM p WHERE id=1')
    c.drain('tables that become InnoDB or are it already', ('t', 'p', 'l', 'm'))


def two_engines():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); INSERT INTO p VALUES(1),(2); SET default_storage_engine=MyISAM; '
          'CREATE TABLE l(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE)')
    c.drain('a table of another engine', ('t', 'p', 'l'))
    c.sql('source', 'USE cdc_test; CREATE TRIGGER g AFTER INSERT ON p FOR EACH ROW INSERT INTO l VALUES(NEW.id,2); INSERT INTO p VALUES(3); '
          'DELETE FROM p WHERE id=2')
    c.drain('a statement that changes tables of two engines', ('t', 'p', 'l'))


def replaced():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE x(id INT PRIMARY KEY); INSERT INTO x VALUES(1); CREATE SEQUENCE IF NOT EXISTS x; CREATE OR REPLACE SEQUENCE x; '
          'DROP SEQUENCE x; CREATE TABLE x(id INT PRIMARY KEY); INSERT INTO x VALUES(2)')
    stopped('a sequence instead of a table', 'took the name of the table cdc_test.x')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.sql('target', 'DROP TABLE cdc_test.x')
    c.enable()
    c.drain('the way out that the error names', ('t', 'x'))


def transaction_versions():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE h(id INT PRIMARY KEY, s BIGINT UNSIGNED GENERATED ALWAYS AS ROW START, '
          'e BIGINT UNSIGNED GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME(s, e)) WITH SYSTEM VERSIONING')
    stopped('versions numbered by transactions', 'numbers the versions of a table by transactions')


def packed():
    c.setup()
    c.sql('source', 'SET GLOBAL log_bin_compress=ON')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    stopped('a compressed log', 'log_bin_compress=OFF')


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


def early():
    c.setup()
    c.sql('source', "SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.e(id INT PRIMARY KEY, a TEXT, b VARCHAR(20) CHARACTER SET latin1)")
    c.sql('target', 'CREATE TABLE cdc_test.e(id INT PRIMARY KEY, a TEXT, b VARCHAR(20)) ENGINE=DuckDB')
    c.sql('source', "INSERT INTO cdc_test.e VALUES(1,CONCAT('s:6:\"',CHAR(0),'*',CHAR(0),'bar\"'),_latin1 x'C3A9')")
    c.enable()
    c.drain('unusual texts written before the first start', ('t',))
    text = 'SELECT id,HEX(a),HEX(CONVERT(b USING utf8mb4)) FROM cdc_test.e'
    c.check('they are the same', c.sql('target', text), c.sql('source', text))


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


SCENARIOS = {'reset': reset, 'reset_alike': reset_alike, 'comments': comments, 'one_database': one_database, 'tables': tables, 'memory': memory, 'big': big, 'sequence': sequence, 'compressed': compressed, 'wide': wide, 'wide_latin1': wide_latin1, 'engines': engines, 'old_times': old_times, 'partial': partial, 'stored': stored, 'precision': precision, 'date_modes': date_modes, 'other_bytes': other_bytes, 'alike': alike, 'zones': zones, 'hidden': hidden, 'converted': converted, 'copied': copied, 'two_engines': two_engines, 'replaced': replaced, 'transaction_versions': transaction_versions, 'packed': packed, 'early': early, 'recoded': recoded, 'recoded_from_latin1': recoded_from_latin1, 'recoded_from_ucs2': recoded_from_ucs2,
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
