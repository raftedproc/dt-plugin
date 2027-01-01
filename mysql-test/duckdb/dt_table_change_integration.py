import json
import os
import subprocess
import sys
import time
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
    "SET foreign_key_checks=0; " + BASE + "CREATE TABLE p(id INT PRIMARY KEY); CREATE TABLE k(id INT PRIMARY KEY, p INT, "
    "CONSTRAINT fk1 FOREIGN KEY(p) REFERENCES p(id)); ALTER TABLE x ADD FOREIGN KEY(v) REFERENCES p(id), ADD z INT; ALTER TABLE k DROP FOREIGN KEY fk1, ADD q INT",
    BASE + "ALTER TABLE x DROP PRIMARY KEY, ADD PRIMARY KEY(id,v); INSERT INTO x VALUES(1,4,'z')",
    BASE + "ALTER TABLE x ADD KEY(v), ADD w INT, ADD CONSTRAINT k CHECK(v>0), ALGORITHM=COPY, LOCK=SHARED; INSERT INTO x VALUES(3,3,'c',1)",
    "CREATE TABLE x(id INT PRIMARY KEY, a TINYTEXT, b CHAR(9), c DECIMAL(5,2), e ENUM('a','b')); INSERT INTO x VALUES(1,'a ','b ',1.25,'b'); "
    "ALTER TABLE x MODIFY a VARCHAR(30), MODIFY b VARCHAR(9), MODIFY c DECIMAL(9,4), MODIFY e ENUM('b','a','c'); "
    "INSERT INTO x VALUES(2,'q','q',3.3,'c')",
    "CREATE TABLE x(id INT PRIMARY KEY, `имя` INT, `a``b` INT) COMMENT 'п'; INSERT INTO x VALUES(1,2,3); "
    "ALTER TABLE x CHANGE `имя` `цена` BIGINT COMMENT 'é', DROP `a``b`",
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
]
CREATES = [
    "CREATE TABLE x(id INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'c', a VARCHAR(9) NOT NULL, b TEXT, PRIMARY KEY(id), UNIQUE KEY ua(a), "
    "KEY ka(a), FULLTEXT KEY(b)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='x'; INSERT INTO x(a,b) VALUES('q','w'); REPLACE INTO x(a) VALUES('q')",
    "CREATE TABLE x(id INT PRIMARY KEY, a TIMESTAMP NOT NULL DEFAULT NOW() ON UPDATE NOW(), b TIMESTAMP NULL, d DATETIME(3) DEFAULT NOW(3)); "
    "INSERT INTO x(id) VALUES(1)",
    "CREATE TABLE x(id INT PRIMARY KEY, a ENUM('x','y é') DEFAULT 'y é', b SET('p','q'), j JSON, y YEAR, ti TIME(2), u UUID, "
    "bi BINARY(3), vb VARBINARY(5), de DECIMAL(30,10) UNSIGNED, bo BOOL, fl FLOAT, db DOUBLE(8,3), lb LONGBLOB, mt MEDIUMTEXT, "
    "CHECK(id>0)); INSERT INTO x VALUES(1,'x','p,q','{\"a\":1}',2024,'-11:12:13.45',UUID(),'a','b',5,1,1.5,2.25,'x','y')",
    "CREATE TABLE x(id INT AUTO_INCREMENT PRIMARY KEY, v INT NOT NULL DEFAULT 7 COMMENT 'z', KEY(v)); INSERT INTO x VALUES(1,1),(2,2); "
    "CREATE TABLE n LIKE x; INSERT INTO n(v) VALUES(5); CREATE TABLE IF NOT EXISTS n LIKE x",
    BASE + "CREATE TABLE n0(PRIMARY KEY(id)) AS SELECT * FROM x WHERE 0; INSERT INTO n0 VALUES(1,1,'q')",
    BASE + "CREATE OR REPLACE TABLE x(k INT PRIMARY KEY, z INT); "
    "INSERT INTO x VALUES(1,2); CREATE OR REPLACE TABLE x LIKE t; INSERT INTO x VALUES(77,1)",
    "CREATE TABLE a(id INT PRIMARY KEY); CREATE TABLE b(id INT PRIMARY KEY); CREATE TABLE d(id INT PRIMARY KEY); INSERT INTO a VALUES(1); "
    "DROP TABLE a,d; INSERT INTO b VALUES(3); DROP TABLE IF EXISTS b, nope, d",
    "SET sql_if_exists=1; CREATE TABLE x(id INT PRIMARY KEY); DROP TABLE nope; RENAME TABLE x TO y; "
    "INSERT INTO y VALUES(1)",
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




BASE_ROWS = BASE + 'CREATE TABLE p(id INT PRIMARY KEY); INSERT INTO p VALUES(1),(2); CREATE TABLE plain(id INT PRIMARY KEY, p INT)'
STOPS = {
    'partition': ('ALTER TABLE x PARTITION BY HASH(id) PARTITIONS 2', 'partition'),
    'truncate_partition': ('ALTER TABLE h TRUNCATE PARTITION p0', 'partition'),
    'partitioned': ('CREATE TABLE n(id INT PRIMARY KEY) PARTITION BY HASH(id) PARTITIONS 2', 'partition'),
    'versioning': ('ALTER TABLE x ADD SYSTEM VERSIONING', 'versioning'),
    'ignore': ('ALTER IGNORE TABLE x ADD UNIQUE(v)', 'IGNORE'),
    'computed': ('ALTER TABLE x ADD u VARCHAR(40) DEFAULT (UUID())', 'computed'),
    'increment': ('ALTER TABLE x ADD n INT AUTO_INCREMENT, ADD KEY(n)', 'AUTO_INCREMENT'),
    'generated': ('ALTER TABLE x ADD g INT AS (v+1) VIRTUAL', 'generated'),
    'invisible': ('ALTER TABLE x ADD i INT INVISIBLE', 'invisible'),
    'charset': ('ALTER TABLE x ADD l VARCHAR(5) CHARACTER SET latin1', 'latin1'),
    'inet': ('ALTER TABLE x ADD a INET6', 'INET6'),
    'engine': ('CREATE TABLE n(id INT PRIMARY KEY) ENGINE=MyISAM', 'MyISAM'),
    'sequence': ('CREATE SEQUENCE sq', 'sequences'),
    'statement': ('SET STATEMENT max_statement_time=60 FOR TRUNCATE TABLE x', 'SET STATEMENT'),
    'cascade_made': ('ALTER TABLE plain ADD FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE', 'CASCADE'),
    'cascade_dropped': ('ALTER TABLE k DROP FOREIGN KEY ck', 'CASCADE'),
    'cascade_renamed': ('ALTER TABLE k RENAME COLUMN p TO q', 'foreign key'),
    'database': ('CREATE OR REPLACE DATABASE cdc_test', 'DATABASE'),
    'select': ('CREATE TABLE n(PRIMARY KEY(id)) AS SELECT * FROM x', 'SELECT'),
}


def target_state():
    tables = c.sql('target', NAMES + TABLES)
    return tables, c.sql('target', NAMES + COLUMNS), {table: c.sql('target', f'SELECT * FROM cdc_test.`{table}` ORDER BY 1') for table in tables}


def stop(name):
    statement, message = STOPS[name]
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.q(id INT PRIMARY KEY); CREATE TABLE cdc_test.k(id INT PRIMARY KEY, p INT, '
          'CONSTRAINT ck FOREIGN KEY(p) REFERENCES cdc_test.q(id) ON DELETE CASCADE); INSERT INTO cdc_test.q VALUES(1),(2); '
          'INSERT INTO cdc_test.k VALUES(1,1),(2,2); CREATE TABLE cdc_test.h(id INT PRIMARY KEY) PARTITION BY HASH(id) PARTITIONS 2')
    c.sql('target', 'CREATE TABLE cdc_test.q(id INT PRIMARY KEY) ENGINE=DuckDB; CREATE TABLE cdc_test.k(id INT PRIMARY KEY, p INT) '
          'ENGINE=DuckDB; INSERT INTO cdc_test.q VALUES(1),(2); INSERT INTO cdc_test.k VALUES(1,1),(2,2); '
          'CREATE TABLE cdc_test.h(id INT PRIMARY KEY) ENGINE=DuckDB')
    c.enable()
    c.sql('source', 'USE cdc_test; ' + BASE_ROWS)
    compare('tables before ' + name, 0)
    before = target_state()
    c.sql('source', 'USE cdc_test; ' + statement)
    for attempt in ('first', 'after OFF and ON'):
        values = c.wait_state('ERROR', allow_error=True)
        error = values['duckdb_cdc_error']
        c.check(f'{name} {attempt}: {error}', message.lower() in error.lower())
        c.check(f'{name} {attempt}: nothing changed', target_state(), before)
        c.check(f'{name} {attempt}: no journal', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
        if attempt == 'first':
            c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
            c.wait_state('STOPPED', allow_error=True)
            c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')


def stops():
    codes = [subprocess.run([sys.executable, '-B', __file__, 'stop:' + name]).returncode for name in STOPS]
    c.check('every statement stops the stream', codes, [0] * len(codes))


def excluded():
    c.setup()
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'].append('--duckdb-cdc-include-tables=cdc_test.*')
    c.start('target')
    c.enable()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE DATABASE other')
    c.sql('source', 'USE other; CREATE TABLE o(id INT PRIMARY KEY, v INT) PARTITION BY HASH(id) PARTITIONS 2; '
          'ALTER TABLE o TRUNCATE PARTITION p0; ALTER TABLE o REMOVE PARTITIONING; ALTER TABLE o ADD g INT AS (v+1); '
          'ALTER TABLE o ADD a INET6, ADD n INT AUTO_INCREMENT, ADD KEY(n); CREATE TABLE g(x GEOMETRY) ENGINE=MyISAM; '
          'CREATE TABLE `a.b`(id INT PRIMARY KEY, v VARCHAR(5) DEFAULT \'a\\0\'); CREATE TABLE c SELECT 1 AS a; CREATE SEQUENCE sq; '
          'ALTER IGNORE TABLE `a.b` ADD q INT; SET STATEMENT max_statement_time=60 FOR ALTER TABLE `a.b` ADD r INT; '
          'DROP TABLE `a.b`, c; DROP SEQUENCE sq; '
          'DROP TABLE g, o')
    c.sql('source', 'USE cdc_test; CREATE TABLE x(id INT PRIMARY KEY); INSERT INTO x VALUES(1)')
    compare('unsupported changes of excluded tables are skipped', 1)
    c.check('nothing of them is on the target', c.sql('target', "SHOW DATABASES LIKE 'other'"), [])


REBUILD = ('ADD w INT AFTER v', 'MODIFY v BIGINT', 'RENAME COLUMN v TO z', "ADD w DATETIME DEFAULT NOW()", "ADD w TIMESTAMP NULL DEFAULT '2024-01-01 00:00:00'",
           "ADD w TIMESTAMP NOT NULL DEFAULT '2024-01-01 00:00:00'",
           "ADD w DATETIME NULL ON UPDATE CURRENT_TIMESTAMP")
NUMBERED = ("CREATE TABLE x(id INT AUTO_INCREMENT PRIMARY KEY, v INT, s VARCHAR(20)); INSERT INTO x VALUES(1,1,'a'),(2,2,'b'); "
            "ALTER TABLE x ADD w INT; ALTER TABLE x ADD deleted_at TIMESTAMP NULL, ADD c INT NOT NULL; ALTER TABLE x DROP w; "
            "ALTER TABLE x ADD IF NOT EXISTS c INT, ADD IF NOT EXISTS d VARCHAR(5) CHARACTER SET utf8 COLLATE utf8_unicode_ci, ORDER BY v; "
            "ALTER TABLE x ADD e VARCHAR(5) CHARACTER SET ascii DEFAULT 'q', ADD f VARCHAR(5) CHARACTER SET binary; "
            "SET character_set_collations='utf8mb4=utf8mb4_unicode_ci'; ALTER TABLE x ADD g VARCHAR(5) CHARACTER SET utf8mb4; "
            "INSERT INTO x(v,c,d,f) VALUES(3,5,'é',x'0041')")


def rebuild(statement):
    c.setup()
    c.enable()
    c.sql('source', NAMES + 'USE cdc_test; ' + NUMBERED)
    compare('columns added to a table with AUTO_INCREMENT', 1)
    c.sql('source', "SET time_zone='+09:00'; USE cdc_test; ALTER TABLE x " + statement)
    end = time.monotonic() + 60
    while time.monotonic() < end:
        values = c.status(True)
        if values['duckdb_cdc_state'] == 'ERROR' and values['duckdb_cdc_error']:
            break
        if c.sql('target', NAMES + COLUMNS) == c.sql('source', NAMES + COLUMNS):
            break
        time.sleep(0.2)
    error = c.status(True)['duckdb_cdc_error']
    if error:
        c.check(statement + ': the engine cannot rebuild the table', 'AUTO_INCREMENT' in error and 'cdc_test.x' in error)
    else:
        compare(statement + ' is applied', 2)


def numbered():
    codes = [subprocess.run([sys.executable, '-B', __file__, f'rebuild:{index}']).returncode for index in range(len(REBUILD))]
    c.check('every change of a table with AUTO_INCREMENT is applied or named', codes, [0] * len(codes))


def databases():
    c.setup()
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'].append('--duckdb-cdc-include-tables=cdc_test.*,made.*')
    c.start('target')
    c.enable()
    c.sql('source', 'CREATE DATABASE made; CREATE DATABASE IF NOT EXISTS made; CREATE TABLE made.m(id INT PRIMARY KEY); '
          'INSERT INTO made.m VALUES(1); CREATE DATABASE other; DROP DATABASE other; INSERT INTO cdc_test.t VALUES(700,1)')
    c.drain('a database of the list is created', ('t',))
    c.check('the table of the new database', c.sql('target', 'SELECT * FROM made.m'), ['1'])
    c.check('a database outside the list is not created', c.sql('target', "SHOW DATABASES LIKE 'other'"), [])
    c.sql('source', 'DROP TABLE made.m; DROP DATABASE made; INSERT INTO cdc_test.t VALUES(701,1)')
    c.drain('an emptied database is dropped on the source', ('t',))
    c.sql('source', 'DROP DATABASE cdc_test')
    error = c.wait_state('ERROR', allow_error=True)['duckdb_cdc_error']
    c.check('a database with transferred tables is not dropped: ' + error, 'DROP DATABASE cdc_test' in error)
    c.check('its tables stay', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.t WHERE id>=700'), ['2'])


SESSION = (BASE + "SET time_zone='+09:00'; "
           "SET character_set_collations='utf8mb4=utf8mb4_unicode_ci,utf8mb3=utf8mb3_unicode_ci'; "
           "ALTER TABLE x ADD a TIMESTAMP NULL DEFAULT '2024-01-01 00:00:00'; "
           "ALTER TABLE x ADD b TIMESTAMP NOT NULL DEFAULT '2024-01-01 00:00:00'; "
           "ALTER TABLE x ALTER COLUMN a SET DEFAULT '2025-06-01 12:00:00'; "
           "ALTER TABLE x ADD c VARCHAR(5) CHARACTER SET utf8mb4; ALTER TABLE x ADD d VARCHAR(5) CHARACTER SET utf8mb3; "
           "CREATE TABLE y(id INT PRIMARY KEY, s VARCHAR(5) CHARACTER SET utf8mb4, t TIMESTAMP NULL DEFAULT '2024-01-01 00:00:00') "
           "DEFAULT CHARSET=utf8mb4; INSERT INTO y(id,s) VALUES(1,'a'); ALTER TABLE y CONVERT TO CHARACTER SET utf8mb3; "
           "SET character_set_collations=''; CREATE TABLE z(id INT PRIMARY KEY, s VARCHAR(5) CHARACTER SET utf8mb4); "
           "ALTER TABLE x ADD e DATETIME NULL ON UPDATE CURRENT_TIMESTAMP; INSERT INTO x(id,v) VALUES(3,3)")


def start_in(zone_source, zone_target):
    os.environ['TZ'] = zone_source
    c.setup()
    c.stop('target')
    os.environ['TZ'] = zone_target
    c.start('target')
    c.enable()


TIMES = BASE + 'ALTER TABLE x ADD a DATETIME DEFAULT NOW(), ADD b TIMESTAMP(3) NOT NULL DEFAULT NOW(3); ' \
    "CREATE TABLE n(id INT PRIMARY KEY, d DATETIME DEFAULT NOW(), e TIMESTAMP NULL DEFAULT '2024-06-01 01:00:00'); INSERT INTO n(id) VALUES(1); " \
    'ALTER TABLE n MODIFY d TIMESTAMP NULL, MODIFY e DATETIME'


def zones():
    start_in('Asia/Tokyo', 'America/Lima')
    c.sql('source', NAMES + 'USE cdc_test; DO SLEEP(1.1); ' + TIMES)
    compare('another time zone without daylight saving', 1)


def daylight():
    start_in('Europe/Berlin', 'UTC')
    c.sql('source', NAMES + 'USE cdc_test; ' + BASE + 'ALTER TABLE x ADD w INT')
    compare('no TIMESTAMP is touched', 1)
    c.sql('source', 'ALTER TABLE cdc_test.x ADD a TIMESTAMP NULL')
    compare('a TIMESTAMP without values', 2)
    c.sql('source', 'ALTER TABLE cdc_test.x MODIFY a DATETIME')
    error = c.wait_state('ERROR', allow_error=True)['duckdb_cdc_error']
    c.check('a TIMESTAMP in a zone with daylight saving: ' + error, 'time zone' in error)


class Held:
    def __init__(self, statement):
        self.proc = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.proc.stdin.write(statement + "; SELECT 'held';\n")
        self.proc.stdin.flush()
        while self.proc.stdout.readline().strip() != 'held':
            c.check('the lock session works', self.proc.poll(), None)

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)


def wait_target(query, expected):
    deadline = time.monotonic() + 30
    while c.sql('target', query) != expected:
        c.status()
        if time.monotonic() > deadline:
            raise TimeoutError(query)
        time.sleep(0.05)


def kill():
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)


SWAP = BASE + "CREATE TABLE n LIKE x; ALTER TABLE n ADD w INT DEFAULT 4; INSERT INTO n SELECT id,v,s,v FROM x"


def restart():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; ' + SWAP)
    compare('two tables before a swap', 0)
    journal = 'SELECT done FROM _duckdb_cdc.ddl_recovery'
    for count, (lock, statement, done) in enumerate((
            ('START TRANSACTION; SELECT id FROM cdc_test.x LIMIT 1', 'RENAME TABLE x TO old, n TO x', ['0']),
            ('LOCK TABLES _duckdb_cdc.checkpoints WRITE', 'RENAME TABLE x TO n, old TO x', ['1']),
            ('START TRANSACTION; SELECT id FROM cdc_test.n LIMIT 1', 'DROP TABLE x, n', ['0']),
    )):
        held = Held(lock)
        c.sql('source', 'USE cdc_test; ' + statement)
        wait_target(journal, done)
        kill()
        held.close()
        c.start('target')
        c.enable()
        compare('recovered: ' + statement, count + 1)
        c.check('journal empty: ' + statement, c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.sql('source', 'USE cdc_test; CREATE TABLE x(id INT PRIMARY KEY); INSERT INTO x VALUES(1)')
    compare('a table to replace', 8)
    held = Held('START TRANSACTION; SELECT id FROM cdc_test.x LIMIT 1')
    c.sql('source', 'CREATE OR REPLACE TABLE cdc_test.x(k INT PRIMARY KEY, z INT)')
    wait_target(journal, ['0'])
    kill()
    held.close()
    c.start('target')
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.x VALUES(1,2)')
    compare('recovered: CREATE OR REPLACE', 9)


def upgrade():
    old = os.environ.get('CDC_TEST_OLD_CDC_PLUGIN')
    if not old:
        print('CDC_TEST_OLD_CDC_PLUGIN is not set, nothing to do')
        return
    new = c.CDC_PLUGIN
    c.CDC_PLUGIN = c.Path(old)
    c.setup()
    c.enable()
    held = Held('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    c.sql('source', 'ALTER TABLE cdc_test.t ADD COLUMN extra INT DEFAULT 7')
    wait_target('SELECT done FROM _duckdb_cdc.ddl_recovery', ['1'])
    kill()
    held.close()
    link = c.ROOT / 'plugins' / 'duckdb_cdc.so'
    link.unlink()
    link.symlink_to(new.resolve())
    c.start('target')
    c.enable()
    c.drain('a journal of the older version')
    c.check('journal empty', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])


def two_phase():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; ' + BASE)
    compare('a table', 0)
    c.sql('source', 'SET SESSION binlog_alter_two_phase=ON; USE cdc_test; ALTER TABLE x ADD w INT DEFAULT 2')
    compare('an ALTER logged in two phases', 1)
    failed = c.run(c.client('source') + ['-e', 'SET SESSION binlog_alter_two_phase=ON; ALTER TABLE cdc_test.x ADD UNIQUE(w)'])
    c.check('the source rolls its ALTER back', 'Duplicate' in failed.stderr)
    c.sql('source', 'INSERT INTO cdc_test.x VALUES(3,3,3,3)')
    compare('a rolled back ALTER', 2)


SCENARIOS = {'numbered': numbered, 'session': lambda: apply([SESSION]), 'databases': databases, 'alters': lambda: apply(ALTERS), 'creates': lambda: apply(CREATES), 'stops': stops,
             'excluded': excluded, 'zones': zones, 'daylight': daylight, 'restart': restart, 'upgrade': upgrade, 'two_phase': two_phase}

if __name__ == '__main__':
    if len(sys.argv) == 1:
        codes = [subprocess.run([sys.executable, '-B', __file__, name]).returncode for name in SCENARIOS]
        sys.exit(1 if any(codes) else 0)
    scenario, code = sys.argv[1], 0
    try:
        if scenario.startswith('stop:'):
            stop(scenario[5:])
        elif scenario.startswith('rebuild:'):
            rebuild(REBUILD[int(scenario[8:])])
        else:
            SCENARIOS[scenario]()
        for node in list(c.SERVERS):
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
    name = scenario.replace(':', '-')
    (c.ROOT / f'dt-table-change-{name}-summary.json').write_text(json.dumps(c.SUMMARY, indent=2))
    print(json.dumps({'status': c.SUMMARY['status'], 'checks': len(c.SUMMARY['checks']), 'artifacts': str(c.ROOT)}))
    sys.exit(code)
