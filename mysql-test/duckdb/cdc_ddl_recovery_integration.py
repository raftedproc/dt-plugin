import fcntl
import json
import os
import queue
import signal
import subprocess
import threading
import time
import traceback
import zlib

import cdc_plugin_integration as c


class Session:
    def __init__(self):
        self.proc = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        self.count = 0

    def read(self):
        for line in self.proc.stdout:
            self.lines.put(line.rstrip('\n'))
        self.lines.put(None)

    def execute(self, sql):
        self.count += 1
        marker = 'ddl_lock_' + str(self.count)
        self.proc.stdin.write(sql + "; SELECT '" + marker + "';\n")
        self.proc.stdin.flush()
        while True:
            line = self.lines.get(timeout=15)
            if line is None or line.startswith('ERROR '):
                raise RuntimeError('lock session failed: ' + repr(line))
            if line == marker:
                return

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)


def wait_query(query, expected):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        actual = c.sql('target', query)
        if actual == expected:
            return
        c.status()
        time.sleep(0.02)
    raise AssertionError('query did not reach ' + repr(expected) + ': ' + query)


MARKER = c.ROOT / 'spool' / 'ddl-done'


def wait_marker():
    deadline = time.monotonic() + 15
    while not MARKER.exists():
        if time.monotonic() > deadline:
            raise AssertionError('finished DDL marker was not written')
        time.sleep(0.02)


def crash():
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)
    c.check('owned target killed', process.returncode, -signal.SIGKILL)


def journal_rows():
    return c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery')


def refused_start(label, message):
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': start is refused', message in values['duckdb_cdc_error'], True)
    c.check(label + ': finished DDL marker kept', MARKER.exists(), True)
    c.check(label + ': DDL journal kept', journal_rows(), ['1'])
    c.stop('target')


def spool_identity_file():
    return c.ROOT / 'spool' / 'identity'


def tampered_identity():
    path = spool_identity_file()
    original = path.read_bytes()
    body = b'CDCI0001other-stream'
    path.write_bytes(body + (zlib.crc32(body) & 0xffffffff).to_bytes(4, 'little'))
    return original


def spool_guard_scenarios():
    original = tampered_identity()
    refused_start('foreign spool identity', 'identity mismatch')
    spool_identity_file().write_bytes(original)
    handle = os.open(str(spool_identity_file()), os.O_RDWR)
    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    try:
        refused_start('busy spool directory', 'directory already in use')
    finally:
        os.close(handle)
    os.chmod(str(c.ROOT / 'spool'), 0o777)
    try:
        refused_start('unsafe spool directory', 'unsafe directory')
    finally:
        os.chmod(str(c.ROOT / 'spool'), 0o700)


def unmarked(statement, tables, change=None, back=None):
    held = Session()
    sessions.append(held)
    held.execute('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    c.sql('source', statement)
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['1'])
    crash()
    held.close()
    MARKER.unlink()
    c.start('target')
    c.sql('target', "UPDATE _duckdb_cdc.ddl_recovery SET done=0,after_table='',after_new=''")
    if change:
        c.sql('target', change)
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        values = c.wait_state('ERROR', allow_error=True)
        c.check('a changed table is refused: ' + statement, 'ambiguous DDL recovery' in values['duckdb_cdc_error'])
        c.disable()
        c.sql('target', back)
    c.enable()
    c.drain('recognised without a marker: ' + statement, tables)
    c.check('journal removed: ' + statement, journal_rows(), ['0'])
    c.check('no service table left: ' + statement, c.sql('target', "SELECT COUNT(*) FROM information_schema.TABLES "
            "WHERE TABLE_SCHEMA='_duckdb_cdc' AND TABLE_NAME='ddl_probe'"), ['0'])


def restart():
    c.start('target')
    c.enable()


def main():
    c.setup()
    c.enable()
    c.drain('initial drain')
    held = Session()
    sessions.append(held)
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.t LIMIT 1')
    c.sql('source', 'TRUNCATE TABLE cdc_test.t')
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['0'])
    crash()
    held.close()
    restart()
    c.drain('prepared TRUNCATE recovered before execution')
    c.check('TRUNCATE journal removed', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(1,10)')
    c.drain('DML resumes after TRUNCATE recovery')

    held = Session()
    sessions.append(held)
    held.execute('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    c.sql('source', 'ALTER TABLE cdc_test.t ADD COLUMN extra INT DEFAULT 7')
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['1'])
    crash()
    held.close()
    restart()
    c.drain('completed ALTER confirmed without duplicate ADD')
    c.check('ALTER journal removed', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.check('ALTER marker removed', MARKER.exists(), False)

    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY,v INT) ENGINE=InnoDB; '
          'INSERT INTO cdc_test.w VALUES(1,20)')
    c.drain('rename seed', ('t', 'u', 'w'))
    held = Session()
    sessions.append(held)
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.w LIMIT 1')
    c.sql('source', 'RENAME TABLE cdc_test.w TO cdc_test.x')
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['0'])
    journal = Session()
    sessions.append(journal)
    journal.execute('LOCK TABLES _duckdb_cdc.ddl_recovery WRITE')
    held.execute('ROLLBACK')
    wait_query("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='cdc_test' AND TABLE_NAME='x'", ['1'])
    crash()
    held.close()
    journal.close()
    restart()
    c.drain('executed RENAME recovered without completion marker', ('t', 'u', 'x'))
    c.check('RENAME journal removed', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.sql('source', 'INSERT INTO cdc_test.x VALUES(2,30)')
    c.drain('DML resumes after RENAME recovery', ('t', 'u', 'x'))
    held = Session()
    sessions.append(held)
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.t LIMIT 1')
    c.sql('source', 'ALTER TABLE cdc_test.t ADD COLUMN marked INT DEFAULT 9')
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['0'])
    journal = Session()
    sessions.append(journal)
    journal.execute('LOCK TABLES _duckdb_cdc.ddl_recovery WRITE')
    held.execute('ROLLBACK')
    wait_marker()
    crash()
    held.close()
    journal.close()
    spool_guard_scenarios()
    restart()
    c.drain('marked ALTER finished without a second ADD', ('t', 'u', 'x'))
    c.check('marked ALTER journal removed', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.check('marked ALTER marker removed', MARKER.exists(), False)
    c.sql('source', 'ALTER TABLE cdc_test.t DROP COLUMN marked')
    unmarked('CREATE TABLE cdc_test.n(id INT PRIMARY KEY, v VARCHAR(9), KEY k(v)) ENGINE=InnoDB', ('t', 'u', 'x', 'n'))
    unmarked("ALTER TABLE cdc_test.t ADD COLUMN later VARCHAR(5) NOT NULL DEFAULT 'a''b'", ('t', 'u', 'x', 'n'))
    unmarked('ALTER TABLE cdc_test.t DROP COLUMN later', ('t', 'u', 'x', 'n'))
    unmarked('CREATE TABLE cdc_test.i(id INT NOT NULL AUTO_INCREMENT, v INT, PRIMARY KEY(id)) ENGINE=InnoDB', ('t', 'i'))
    c.sql('source', 'INSERT INTO cdc_test.i(v) VALUES(1),(2)')
    c.drain('rows with AUTO_INCREMENT', ('t', 'i'))
    unmarked('ALTER TABLE cdc_test.i ADD COLUMN w INT DEFAULT 3', ('t', 'i'))
    unmarked('CREATE TABLE cdc_test.o(id INT PRIMARY KEY) ENGINE=InnoDB', ('t',),
             'INSERT INTO cdc_test.o VALUES(7)', 'DELETE FROM cdc_test.o')
    unmarked('ALTER TABLE cdc_test.t ADD COLUMN q INT', ('t',),
             'ALTER TABLE cdc_test.t ADD COLUMN foreign_change INT', 'ALTER TABLE cdc_test.t DROP COLUMN foreign_change')
    unmarked('CREATE TABLE cdc_test.r(id INT PRIMARY KEY, v INT) ENGINE=InnoDB', ('t',),
             'ALTER TABLE cdc_test.r ADD COLUMN foreign_change INT', 'ALTER TABLE cdc_test.r DROP COLUMN foreign_change')
    c.sql('source', 'CREATE TABLE cdc_test.m(id INT PRIMARY KEY, v INT) ENGINE=InnoDB; ALTER TABLE cdc_test.m ADD COLUMN a INT; '
          "ALTER TABLE cdc_test.m ADD COLUMN b VARCHAR(5) DEFAULT 'x'; INSERT INTO cdc_test.m VALUES(1,1,1,'y')")
    unmarked('ALTER TABLE cdc_test.m ADD COLUMN c CHAR(12)', ('t', 'm'))
    unmarked('ALTER TABLE cdc_test.m DROP COLUMN v', ('t', 'm'))
    unmarked('ALTER TABLE cdc_test.m ADD COLUMN d DECIMAL(5,2) NOT NULL DEFAULT 1.5', ('t', 'm'))
    c.sql('source', 'RENAME TABLE cdc_test.m TO cdc_test.m2; ALTER TABLE cdc_test.m2 ADD COLUMN e DATETIME')
    unmarked('ALTER TABLE cdc_test.m2 ADD COLUMN f BIGINT UNSIGNED DEFAULT 7', ('t', 'm2'))
    unmarked('ALTER TABLE cdc_test.m2 DROP COLUMN a', ('t', 'm2'))
    unmarked('SET NAMES utf8mb4; CREATE TABLE cdc_test.r2(id INT PRIMARY KEY, `\u0438.\u043c#\u044f` INT) ENGINE=InnoDB', ('t', 'r2'))
    unmarked('SET NAMES utf8mb4; ALTER TABLE cdc_test.r2 ADD COLUMN `\u0446\u0435\u043d\u0430` INT DEFAULT 3', ('t', 'r2'))
    c.sql('source', 'CREATE TABLE cdc_test.k(a INT, id INT PRIMARY KEY, b INT) ENGINE=InnoDB; '
          'ALTER TABLE cdc_test.k ADD COLUMN c INT; INSERT INTO cdc_test.k VALUES(1,1,1,1)')
    unmarked('ALTER TABLE cdc_test.k DROP COLUMN a', ('t', 'k'))
    unmarked('CREATE TABLE cdc_test.m(id INT PRIMARY KEY, v INT) ENGINE=InnoDB', ('t', 'm', 'm2'))
    before = c.sql('target', 'SELECT sequence,file,position FROM _duckdb_cdc.checkpoints')
    held = Session()
    sessions.append(held)
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.t LIMIT 1')
    c.sql('source', 'ALTER TABLE cdc_test.t ADD COLUMN unconfirmed INT DEFAULT 11')
    wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['0'])
    journal = Session()
    sessions.append(journal)
    journal.execute('LOCK TABLES _duckdb_cdc.ddl_recovery WRITE')
    held.execute('ROLLBACK')
    wait_query("SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='cdc_test' "
               "AND TABLE_NAME='t' AND COLUMN_NAME='unconfirmed'", ['1'])
    wait_marker()
    crash()
    MARKER.unlink()
    held.close()
    journal.close()
    c.start('target')
    c.sql('target', 'ALTER TABLE cdc_test.t ALTER COLUMN unconfirmed SET DEFAULT 12')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('unmarked ALTER with another result remains fail closed', 'ambiguous DDL recovery' in values['duckdb_cdc_error'])
    c.check('ambiguous ALTER preserves checkpoint',
            c.sql('target', 'SELECT sequence,file,position FROM _duckdb_cdc.checkpoints'), before)
    c.check('ambiguous ALTER preserves journal', c.sql('target', 'SELECT done FROM _duckdb_cdc.ddl_recovery'), ['0'])
    c.SUMMARY['status'] = 'pass'


sessions = []
code = 0
try:
    main()
except BaseException:
    code = 1
    c.SUMMARY['status'] = 'fail'
    c.SUMMARY['traceback'] = traceback.format_exc()
    print(c.SUMMARY['traceback'])
finally:
    for node in list(c.SERVERS):
        try:
            c.stop(node)
        except BaseException:
            code = 1
            c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
    for session in sessions:
        try:
            session.close()
        except BaseException:
            code = 1
            c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
    for handle in c.HANDLES:
        handle.close()
    (c.ROOT / 'ddl-recovery-summary.json').write_text(json.dumps(c.SUMMARY, indent=2))
    print(json.dumps({'status': c.SUMMARY['status'], 'checks': len(c.SUMMARY['checks']), 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
