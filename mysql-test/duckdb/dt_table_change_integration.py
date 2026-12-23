import json
import subprocess
import sys
import traceback

import cdc_plugin_integration as c

COLUMNS = ("SELECT TABLE_NAME,COLUMN_NAME,ORDINAL_POSITION,COALESCE(COLUMN_DEFAULT,'~'),IS_NULLABLE,COLUMN_TYPE,"
           "COALESCE(COLLATION_NAME,'-'),EXTRA,HEX(COLUMN_COMMENT) FROM information_schema.COLUMNS "
           "WHERE TABLE_SCHEMA='cdc_test' AND TABLE_NAME NOT IN ('t','u') ORDER BY 1,3")
TABLES = "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='cdc_test' AND TABLE_NAME NOT IN ('t','u') ORDER BY 1"
NAMES = 'SET NAMES utf8mb4; '
BASE = "CREATE TABLE x(id INT PRIMARY KEY, v INT, s VARCHAR(20)); INSERT INTO x VALUES(1,1,'a'),(2,2,'b'); "

ALTERS = [
    BASE + "ALTER TABLE x ADD COLUMN a INT, ADD COLUMN b VARCHAR(9) NOT NULL DEFAULT '' AFTER v, ADD c INT FIRST; "
    "INSERT INTO x VALUES(1,3,3,'z','c',7); UPDATE x SET v=5 WHERE id=1; DELETE FROM x WHERE id=2",
    BASE + "ALTER TABLE x ADD a INT NOT NULL, ADD b VARCHAR(5) NOT NULL, ADD c DATETIME NOT NULL, ADD d ENUM('x','y') NOT NULL",
    BASE + "ALTER TABLE x ADD a INT COMMENT 'no\\'te \\\\ é'; ALTER TABLE x COMMENT='x\\\\', ALTER v SET DEFAULT 5, ALTER s SET DEFAULT 'q'; "
    "INSERT INTO x(id) VALUES(3); ALTER TABLE x ALTER v DROP DEFAULT",
    BASE + "DO SLEEP(1.1); ALTER TABLE x ADD a DATETIME DEFAULT NOW(), ADD b TIMESTAMP(3) NOT NULL DEFAULT NOW(3) ON UPDATE NOW(3), "
    "ADD d DATETIME(6) DEFAULT NOW(6); INSERT INTO x(id) VALUES(3)",
    "SET time_zone='+07:00'; " + BASE + "ALTER TABLE x ADD a DATETIME DEFAULT NOW(), ADD b TIMESTAMP NOT NULL DEFAULT NOW()",
    BASE + "ALTER TABLE x MODIFY v BIGINT; INSERT INTO x VALUES(3,30000000000,'c'); ALTER TABLE x MODIFY s VARCHAR(40) FIRST",
    BASE + "ALTER TABLE x CHANGE v s VARCHAR(5) NOT NULL, CHANGE s v VARCHAR(30); INSERT INTO x VALUES(3,3,'c'); "
    "ALTER TABLE x RENAME COLUMN v TO w",
    BASE + "ALTER TABLE x ADD y INT DEFAULT 5, DROP v, RENAME TO y; INSERT INTO y VALUES(3,'c',7); ALTER TABLE y RENAME z",
    BASE + "UPDATE x SET s=v; SET sql_mode=''; ALTER TABLE x MODIFY v VARCHAR(1), MODIFY s INT; INSERT INTO x VALUES(3,3,4)",
    BASE + "UPDATE x SET v=NULL,s=NULL WHERE id=2; SET sql_mode=''; ALTER TABLE x MODIFY v INT NOT NULL, "
    "MODIFY s VARCHAR(20) NOT NULL DEFAULT 'z'",
    "SET time_zone='+05:00'; CREATE TABLE x(id INT PRIMARY KEY, d DATETIME, e TIMESTAMP NULL); "
    "INSERT INTO x VALUES(1,'2024-01-01 01:00:00','2024-06-01 01:00:00'); ALTER TABLE x MODIFY d TIMESTAMP NULL, MODIFY e DATETIME",
    "CREATE TABLE x(id INT PRIMARY KEY, d DATETIME, e TIMESTAMP NULL); INSERT INTO x VALUES(1,'2024-01-01 01:00:00','2024-06-01 01:00:00'); "
    "ALTER TABLE x MODIFY d TIMESTAMP NULL, MODIFY e DATETIME",
    BASE + "ALTER TABLE x DROP PRIMARY KEY, ADD PRIMARY KEY(id,v); INSERT INTO x VALUES(1,4,'z')",
    BASE + "ALTER TABLE x ADD KEY(v), ADD w INT, ADD CONSTRAINT k CHECK(v>0), ALGORITHM=COPY, LOCK=SHARED; INSERT INTO x VALUES(3,3,'c',1)",
    "CREATE TABLE x(id INT PRIMARY KEY, a TINYTEXT, b CHAR(9), c DECIMAL(5,2), e ENUM('a','b')); INSERT INTO x VALUES(1,'a ','b ',1.25,'b'); "
    "ALTER TABLE x MODIFY a VARCHAR(30), MODIFY b VARCHAR(9), MODIFY c DECIMAL(9,4), MODIFY e ENUM('b','a','c'); "
    "INSERT INTO x VALUES(2,'q','q',3.3,'c')",
    "CREATE TABLE x(id INT PRIMARY KEY, `имя` INT, `a``b` INT) COMMENT 'п'; INSERT INTO x VALUES(1,2,3); "
    "ALTER TABLE x CHANGE `имя` `цена` BIGINT COMMENT 'é', DROP `a``b`",
    BASE + "ALTER TABLE x ADD IF NOT EXISTS v INT, ADD IF NOT EXISTS w INT, DROP IF EXISTS nope, MODIFY IF EXISTS nn INT",
    BASE + "ALTER TABLE x CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_bin; ALTER TABLE x DEFAULT COLLATE utf8mb4_general_ci; "
    "ALTER TABLE x ADD w VARCHAR(5); INSERT INTO x VALUES(3,2,'a','b')",
    "SET SESSION explicit_defaults_for_timestamp=0; CREATE TABLE x(id INT PRIMARY KEY, a TIMESTAMP, b TIMESTAMP, d TIMESTAMP NULL); "
    "INSERT INTO x(id,b) VALUES(1,'2024-01-01'); SET sql_mode=''; ALTER TABLE x ADD e TIMESTAMP; ALTER TABLE x MODIFY d TIMESTAMP",
    "SET sql_mode='ALLOW_INVALID_DATES'; CREATE TABLE x(id INT PRIMARY KEY, d DATE, m DATETIME, e ENUM('a','b'), v VARCHAR(5)); "
    "INSERT INTO x VALUES(1,'0000-00-00','2024-00-10 01:00:00','z','q'),(2,'2024-01-01',NULL,'a','w'); "
    "SET sql_mode='STRICT_TRANS_TABLES,NO_ZERO_DATE,NO_ZERO_IN_DATE'; ALTER TABLE x ADD a INT AFTER id; ALTER TABLE x MODIFY v VARCHAR(50); "
    "ALTER TABLE x ADD b DATE DEFAULT '2024-02-03' AFTER d; SET sql_mode='NO_ZERO_DATE,NO_ZERO_IN_DATE'; ALTER TABLE x ADD f INT FIRST",
    "SET sql_mode='ANSI_QUOTES'; CREATE TABLE \"x\"(\"id\" INT PRIMARY KEY, \"v v\" INT DEFAULT '4'); INSERT INTO x(id) VALUES(1); "
    "ALTER TABLE \"x\" ADD \"w\" VARCHAR(5) DEFAULT 'a\"b'",
    "SET sql_mode='ORACLE'; CREATE TABLE x(id NUMBER(5) PRIMARY KEY, v VARCHAR2(5), d DATE, r RAW(5), l CLOB); "
    "INSERT INTO x VALUES(1,'a',NOW(),'z','q')",
    "SET sql_mode='PIPES_AS_CONCAT,NO_BACKSLASH_ESCAPES'; CREATE TABLE x(id INT PRIMARY KEY, v VARCHAR(20) DEFAULT ('a' || 'b\\')); "
    "INSERT INTO x(id) VALUES(1)",
]
CREATES = [
    "CREATE TABLE x(id INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'c', a VARCHAR(9) NOT NULL, b TEXT, PRIMARY KEY(id), UNIQUE KEY ua(a), "
    "KEY ka(a), FULLTEXT KEY(b)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='x'; INSERT INTO x(a,b) VALUES('q','w'); REPLACE INTO x(a) VALUES('q')",
    "CREATE TABLE x(id INT PRIMARY KEY, a TIMESTAMP NOT NULL DEFAULT NOW() ON UPDATE NOW(), b TIMESTAMP NULL, d DATETIME(3) DEFAULT NOW(3)); "
    "INSERT INTO x(id) VALUES(1)",
    "CREATE TABLE x(id INT PRIMARY KEY, a ENUM('x','y é') DEFAULT 'y é', b SET('p','q'), j JSON, y YEAR, ti TIME(2), u UUID, i4 INET4, "
    "i6 INET6, bi BINARY(3), vb VARBINARY(5), de DECIMAL(30,10) UNSIGNED, bo BOOL, fl FLOAT, db DOUBLE(8,3), lb LONGBLOB, mt MEDIUMTEXT, "
    "CHECK(id>0)); INSERT INTO x VALUES(1,'x','p,q','{\"a\":1}',2024,'-11:12:13.45',UUID(),'1.2.3.4','::1','a','b',5,1,1.5,2.25,'x','y')",
    "CREATE TABLE x(id INT AUTO_INCREMENT PRIMARY KEY, v INT NOT NULL DEFAULT 7 COMMENT 'z', KEY(v)); INSERT INTO x VALUES(1,1),(2,2); "
    "CREATE TABLE n LIKE x; INSERT INTO n(v) VALUES(5); CREATE TABLE IF NOT EXISTS n LIKE x",
    BASE + "CREATE TABLE n(PRIMARY KEY(id)) AS SELECT * FROM x; INSERT INTO n VALUES(3,3,'c'); "
    "CREATE TABLE n0(PRIMARY KEY(id)) AS SELECT * FROM x WHERE 0; INSERT INTO n0 VALUES(1,1,'q')",
    BASE + "CREATE OR REPLACE TABLE x(id INT PRIMARY KEY) SELECT 5 AS id; CREATE OR REPLACE TABLE x(k INT PRIMARY KEY, z INT); "
    "INSERT INTO x VALUES(1,2); CREATE OR REPLACE TABLE x LIKE t; INSERT INTO x VALUES(77,1)",
    "CREATE TABLE a(id INT PRIMARY KEY); CREATE TABLE b(id INT PRIMARY KEY); CREATE TABLE d(id INT PRIMARY KEY); INSERT INTO a VALUES(1); "
    "DROP TABLE a,d; INSERT INTO b VALUES(3); DROP TABLE IF EXISTS b, nope, d",
    "CREATE TABLE x(id INT PRIMARY KEY, v INT) PARTITION BY HASH(id) PARTITIONS 4; INSERT INTO x VALUES(1,1),(2,2); "
    "ALTER TABLE x ADD PARTITION PARTITIONS 2; ALTER TABLE x COALESCE PARTITION 1; ALTER TABLE x REMOVE PARTITIONING; INSERT INTO x VALUES(3,3)",
    "CREATE TABLE x(id INT PRIMARY KEY) ENGINE=MyISAM; INSERT INTO x VALUES(1); CREATE TABLE y(id INT PRIMARY KEY) ENGINE=Aria; "
    "INSERT INTO y VALUES(2); CREATE TABLE z(id INT PRIMARY KEY) ENGINE=MEMORY; INSERT INTO z VALUES(3)",
    "SET sql_if_exists=1; CREATE TABLE x(id INT PRIMARY KEY); DROP TABLE nope; ALTER TABLE nope ADD x INT; RENAME TABLE nope TO z, x TO y; "
    "INSERT INTO y VALUES(1)",
]
TABLE_NAMES = [
    "CREATE TABLE `\u0422\u0430\u0431\u043b\u0438\u0446\u0430`(id INT PRIMARY KEY, v INT); INSERT INTO `\u0422\u0430\u0431\u043b\u0438\u0446\u0430` VALUES(1,2); "
    "ALTER TABLE `\u0422\u0430\u0431\u043b\u0438\u0446\u0430` ADD w INT; RENAME TABLE `\u0422\u0430\u0431\u043b\u0438\u0446\u0430` TO `\u0437\u0430\u043a\u0430\u0437`; "
    "INSERT INTO `\u0437\u0430\u043a\u0430\u0437` VALUES(2,2,3); CREATE TABLE `a.b/c#d f`(id INT PRIMARY KEY); INSERT INTO `a.b/c#d f` VALUES(1); "
    "CREATE TABLE `my-t` LIKE `\u0437\u0430\u043a\u0430\u0437`; INSERT INTO `my-t` VALUES(1,1,1)",
    "CREATE TABLE `\u0411.\u0442`(id INT PRIMARY KEY); CREATE TABLE `\u0447`(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES `\u0411.\u0442`(id) "
    "ON DELETE CASCADE); INSERT INTO `\u0411.\u0442` VALUES(1),(2); INSERT INTO `\u0447` VALUES(1,1),(2,2); DELETE FROM `\u0411.\u0442` WHERE id=1; "
    "RENAME TABLE `\u0411.\u0442` TO `\u0431`, `\u0447` TO `\u0411.\u0442`; DELETE FROM `\u0431`",
]
PARTITIONS = [
    "CREATE TABLE x(id INT, d DATE, PRIMARY KEY(id,d)) PARTITION BY RANGE(TO_DAYS(d))(PARTITION a VALUES LESS THAN(TO_DAYS('2024-01-01')), "
    "PARTITION b VALUES LESS THAN(TO_DAYS('2024-02-01')), PARTITION m VALUES LESS THAN MAXVALUE); INSERT INTO x VALUES(1,'2023-05-05'),"
    "(2,'2024-01-01'),(3,'2024-01-31'),(4,'2024-02-01'); ALTER TABLE x DROP PARTITION b; INSERT INTO x VALUES(9,'2024-01-05')",
    "CREATE TABLE x(id INT PRIMARY KEY, v INT) PARTITION BY RANGE(id)(PARTITION a VALUES LESS THAN(5), PARTITION b VALUES LESS THAN(10), "
    "PARTITION m VALUES LESS THAN MAXVALUE); INSERT INTO x VALUES(-1,1),(4,1),(5,1),(9,1),(10,1); ALTER TABLE x TRUNCATE PARTITION b; "
    "ALTER TABLE x REORGANIZE PARTITION m INTO (PARTITION n VALUES LESS THAN(20), PARTITION o VALUES LESS THAN MAXVALUE); "
    "INSERT INTO x VALUES(15,1),(25,1); ALTER TABLE x DROP PARTITION n, a",
    "CREATE TABLE x(id INT, y YEAR, PRIMARY KEY(id,y)) PARTITION BY LIST(y)(PARTITION a VALUES IN(2020,2021), PARTITION b DEFAULT); "
    "INSERT INTO x VALUES(1,2020),(2,2021),(3,2022); ALTER TABLE x DROP PARTITION b; ALTER TABLE x ADD PARTITION(PARTITION c VALUES IN(2030)); "
    "INSERT INTO x VALUES(7,2030); ALTER TABLE x TRUNCATE PARTITION a",
    "CREATE TABLE x(id INT, a INT, d DATE, PRIMARY KEY(id,a,d)) PARTITION BY RANGE COLUMNS(a,d)(PARTITION a VALUES LESS THAN(5,'2024-01-01'), "
    "PARTITION b VALUES LESS THAN(7,MAXVALUE), PARTITION m VALUES LESS THAN(MAXVALUE,MAXVALUE)); INSERT INTO x VALUES(1,4,'2025-01-01'),"
    "(2,5,'2023-01-01'),(3,5,'2024-01-01'),(4,7,'2025-01-01'),(5,8,'2020-01-01'); ALTER TABLE x DROP PARTITION b",
    "CREATE TABLE x(id INT PRIMARY KEY, v INT) PARTITION BY HASH(id) PARTITIONS 3; INSERT INTO x VALUES(-4,1),(0,1),(1,1),(2,2),(3,3),(4,4); "
    "ALTER TABLE x TRUNCATE PARTITION p1; ALTER TABLE x ADD PARTITION PARTITIONS 1; ALTER TABLE x TRUNCATE PARTITION p0",
    "SET time_zone='+05:00'; CREATE TABLE x(id INT, e TIMESTAMP NOT NULL, PRIMARY KEY(id,e)) PARTITION BY RANGE(UNIX_TIMESTAMP(e))"
    "(PARTITION a VALUES LESS THAN(UNIX_TIMESTAMP('2024-01-01 00:00:00')), PARTITION m VALUES LESS THAN MAXVALUE); "
    "INSERT INTO x VALUES(1,'2023-12-31 23:59:59'),(2,'2024-01-01 00:00:00'); ALTER TABLE x DROP PARTITION a",
]
PARENT = 'CREATE TABLE p(id INT PRIMARY KEY, k INT); INSERT INTO p VALUES(1,10),(2,20),(3,30); '
CHILD = 'CREATE TABLE x(id INT PRIMARY KEY, p INT%s); INSERT INTO x VALUES(1,1),(2,2),(3,3); '
KEYS = [
    PARENT + CHILD % ', CONSTRAINT fk FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE' + 'DELETE FROM p WHERE id=1',
    PARENT + CHILD % ', FOREIGN KEY(p) REFERENCES p(id) ON DELETE SET NULL ON UPDATE CASCADE' + 'DELETE FROM p WHERE id=1; UPDATE p SET id=9 WHERE id=2',
    PARENT + CHILD % ' REFERENCES p(id) ON DELETE CASCADE' + 'DELETE FROM p WHERE id=1',
    PARENT + CHILD % '' + 'ALTER TABLE x ADD CONSTRAINT y FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE; DELETE FROM p WHERE id=1; '
    'ALTER TABLE x DROP FOREIGN KEY y; DELETE FROM p WHERE id=2',
    PARENT + CHILD % '' + 'ALTER TABLE x ADD CONSTRAINT q FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE; ALTER TABLE x RENAME COLUMN p TO zz; '
    'ALTER TABLE p CHANGE id idd INT, ADD f INT FIRST; DELETE FROM p WHERE idd=2; RENAME TABLE x TO y, p TO p2; DELETE FROM p2 WHERE idd=1',
    PARENT + CHILD % '' + 'ALTER TABLE x ADD CONSTRAINT q FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE, ADD w INT, RENAME TO y; '
    'DELETE FROM p WHERE id=2; CREATE TABLE d(id INT PRIMARY KEY, y INT, FOREIGN KEY(y) REFERENCES y(id) ON DELETE CASCADE); '
    'INSERT INTO d VALUES(1,1),(3,3); DELETE FROM p WHERE id=1',
    'SET foreign_key_checks=0; ' + CHILD % ', FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE' + PARENT + 'SET foreign_key_checks=1; '
    'DELETE FROM p WHERE id=1; CREATE OR REPLACE TABLE x(id INT PRIMARY KEY, p INT); INSERT INTO x VALUES(1,2); DELETE FROM p WHERE id=2',
    'CREATE TABLE x(id INT PRIMARY KEY, up INT, FOREIGN KEY(up) REFERENCES x(id) ON DELETE CASCADE); INSERT INTO x VALUES(1,NULL),(2,1),(3,2); '
    'DELETE FROM x WHERE id=1',
    PARENT + 'CREATE TABLE x(id INT PRIMARY KEY, p INT, KEY(p), CONSTRAINT z FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE) '
    'SELECT 1 id, 1 p; DELETE FROM p WHERE id=1',
]


def compare(label, count):
    c.sql('source', f'INSERT INTO cdc_test.t VALUES({count + 1000},1)')
    c.drain(label, ('t',))
    tables = c.sql('source', NAMES + TABLES)
    c.check('tables after ' + label, c.sql('target', NAMES + TABLES), tables)
    c.check('columns after ' + label, c.sql('target', NAMES + COLUMNS), c.sql('source', NAMES + COLUMNS))
    for table in tables:
        rows = f"{NAMES}SET time_zone='+00:00'; SELECT * FROM cdc_test.`{table}`"
        c.check(f'rows of {table} after ' + label, sorted(c.sql('target', rows)), sorted(c.sql('source', rows)))
    return tables


def apply(cases):
    c.setup()
    c.enable()
    for count, case in enumerate(cases):
        c.sql('source', NAMES + 'USE cdc_test; ' + case)
        tables = compare(case, count)
        if tables:
            c.sql('source', NAMES + 'USE cdc_test; SET foreign_key_checks=0; ' + '; '.join(f'DROP TABLE `{table}`' for table in tables))


def old_partitions():
    c.setup()
    rows = 'INSERT INTO cdc_test.x VALUES(1,1),(15,2),(50,3)'
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.x(id INT PRIMARY KEY, v INT) PARTITION BY RANGE(id)'
          '(PARTITION a VALUES LESS THAN(10), PARTITION b VALUES LESS THAN(20), PARTITION m VALUES LESS THAN MAXVALUE); ' + rows)
    c.sql('target', 'CREATE TABLE cdc_test.x(id INT PRIMARY KEY, v INT) ENGINE=DuckDB; ' + rows)
    c.enable()
    c.sql('source', 'USE cdc_test; UPDATE x SET v=v+1; ALTER TABLE x DROP PARTITION b')
    compare('a partition of a table that was there before', 1)
    c.stop('target')
    c.start('target')
    c.enable()
    c.sql('source', 'USE cdc_test; INSERT INTO x VALUES(12,1); ALTER TABLE x DROP PARTITION a')
    compare('a partition after a restart', 2)


def databases():
    c.setup()
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'].append('--duckdb-cdc-include-tables=cdc_test.*,shop.*')
    c.start('target')
    c.enable()
    rows = NAMES + 'SELECT * FROM shop.w ORDER BY id; SELECT * FROM shop.x ORDER BY id'
    c.sql('source', NAMES + "CREATE DATABASE shop CHARACTER SET latin1; CREATE TABLE shop.w(id INT PRIMARY KEY, v VARCHAR(5)); "
          "INSERT INTO shop.w VALUES(1,'\u00e9'); ALTER DATABASE shop CHARACTER SET utf8mb4; "
          "CREATE TABLE shop.x(id INT PRIMARY KEY, v VARCHAR(5)); INSERT INTO shop.x VALUES(1,'\u044f'); INSERT INTO cdc_test.t VALUES(900,1)")
    c.drain('a new database and another character set for it')
    c.check('its rows', c.sql('target', rows), c.sql('source', rows))
    c.sql('target', 'SET SESSION sql_log_bin=0; CREATE VIEW shop.report AS SELECT 1')
    c.sql('source', 'CREATE DATABASE other; DROP DATABASE other; DROP DATABASE shop; INSERT INTO cdc_test.t VALUES(901,1)')
    c.drain('a dropped database')
    c.check('only its tables are gone', c.sql('target', 'SHOW TABLES FROM shop'), ['report'])
    c.sql('target', 'SET SESSION sql_log_bin=0; DROP VIEW shop.report')
    c.sql('source', 'CREATE DATABASE shop; CREATE TABLE shop.x(id INT PRIMARY KEY); INSERT INTO shop.x VALUES(5); DROP DATABASE shop; '
          'INSERT INTO cdc_test.t VALUES(902,1)')
    c.drain('a database created and dropped again')
    c.check('no database', c.sql('target', "SHOW DATABASES LIKE 'shop'"), [])


def refused(label, statement, message):
    c.sql('source', statement)
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': ' + values['duckdb_cdc_error'], message in values['duckdb_cdc_error'])


def rows_not_in_the_log():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE x(id INT PRIMARY KEY) PARTITION BY RANGE(id)(PARTITION a VALUES LESS THAN(10), '
          'PARTITION b VALUES LESS THAN(20)); ALTER TABLE x DROP PARTITION a; INSERT INTO x VALUES(15)')
    compare('an empty partition is dropped', 1)
    c.sql('source', 'USE cdc_test; CREATE TABLE y(id INT PRIMARY KEY) PARTITION BY KEY(id) PARTITIONS 2; ALTER TABLE y TRUNCATE PARTITION p0')
    compare('an empty table with another kind of partitions', 2)
    refused('a table with rows', 'ALTER TABLE cdc_test.x ADD n INT AUTO_INCREMENT, ADD KEY(n)', 'numbers the rows that exist')


def nulls():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; SET sql_mode=''; CREATE TABLE x(id INT PRIMARY KEY, v INT, w INT); INSERT INTO x VALUES(1,1,NULL); "
          "ALTER TABLE x ADD a INT, MODIFY v INT NOT NULL")
    compare('a column without NULLs', 1)
    refused('a column with NULLs', "SET sql_mode=''; ALTER TABLE cdc_test.x ADD b INT, MODIFY w INT NOT NULL", '`w` became NOT NULL')


def without_a_key():
    c.setup()
    c.enable()
    refused('the default of the target', 'CREATE TABLE cdc_test.x(a INT)', 'duckdb_require_primary_key=OFF')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('target', 'SET GLOBAL duckdb_require_primary_key=OFF')
    c.enable()
    for count, case in enumerate((
            "INSERT INTO x VALUES(1),(1),(NULL),(NULL); DELETE FROM x WHERE a=1 LIMIT 1; UPDATE x SET a=5 WHERE a IS NULL LIMIT 1",
            "CREATE TABLE y(id INT PRIMARY KEY, v INT); INSERT INTO y VALUES(1,1),(2,2); BEGIN; UPDATE y SET v=9; INSERT INTO x VALUES(7),(7); "
            "DELETE FROM y WHERE id=1; UPDATE x SET a=8 WHERE a=7 LIMIT 1; COMMIT",
            "CREATE TABLE z(a FLOAT, d DECIMAL(30,10), s VARCHAR(20), e ENUM('a','b'), t DATETIME(6), b BLOB, j TEXT); "
            "INSERT INTO z VALUES(0.1,1.5,'ёж','a','2024-01-02 03:04:05.678','q','я'),(0.1,1.5,'ёж','a','2024-01-02 03:04:05.678','q','я'); "
            "UPDATE z SET a=a*3 LIMIT 1; DELETE FROM z WHERE s='ёж' LIMIT 1",
            "CREATE TABLE w(id INT PRIMARY KEY, v INT); INSERT INTO w VALUES(1,1),(2,1); ALTER TABLE w DROP PRIMARY KEY; INSERT INTO w VALUES(1,1); "
            "DELETE FROM w WHERE id=1 LIMIT 1; ALTER TABLE w ADD PRIMARY KEY(id); UPDATE w SET v=5",
            "CREATE TABLE p(id INT PRIMARY KEY); CREATE TABLE k(p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE); "
            "INSERT INTO p VALUES(1),(2); INSERT INTO k VALUES(1),(1),(2),(NULL); UPDATE p SET id=5 WHERE id=1; DELETE FROM p WHERE id=2")):
        c.sql('source', NAMES + 'USE cdc_test; ' + case)
        compare('a table without a key ' + str(count), count)
    c.sql('source', 'USE cdc_test; CREATE TABLE r(rowid INT); INSERT INTO r VALUES(1),(1)')
    compare('a column named rowid', 9)
    c.sql('source', 'DELETE FROM cdc_test.r LIMIT 1')
    c.check('a row that cannot be named stops', c.wait_state('ERROR', allow_error=True)['duckdb_cdc_state'], 'ERROR')


SCENARIOS = {'alters': lambda: apply(ALTERS), 'creates': lambda: apply(CREATES), 'keys': lambda: apply(KEYS), 'names': lambda: apply(TABLE_NAMES), 'partitions': lambda: apply(PARTITIONS),
             'old_partitions': old_partitions,
             'nulls': nulls, 'databases': databases, 'unlogged': rows_not_in_the_log, 'keyless': without_a_key}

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
    (c.ROOT / ('dt-table-change-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
