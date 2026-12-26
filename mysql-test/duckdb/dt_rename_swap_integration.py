import json
import os
import queue
import random
import signal
import subprocess
import sys
import threading
import time
import traceback

import cdc_plugin_integration as c

SWAP = 'RENAME TABLE cdc_test.t TO cdc_test.t_old, cdc_test.u TO cdc_test.t, cdc_test.t_old TO cdc_test.u'
JOURNAL = 'SELECT done FROM _duckdb_cdc.ddl_recovery'
SESSIONS = []


class Session:
    def __init__(self):
        self.proc = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        self.count = 0
        SESSIONS.append(self)

    def read(self):
        for line in self.proc.stdout:
            self.lines.put(line.rstrip('\n'))
        self.lines.put(None)

    def execute(self, query):
        self.count += 1
        marker = 'swap_lock_' + str(self.count)
        self.proc.stdin.write(query + "; SELECT '" + marker + "';\n")
        self.proc.stdin.flush()
        while True:
            line = self.lines.get(timeout=15)
            if line is None or line.startswith('ERROR '):
                raise RuntimeError('lock session failed: ' + repr(line))
            if line == marker:
                return

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.close()
            except BrokenPipeError:
                pass
            self.proc.wait(timeout=10)


def exists(database, table):
    return ("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='" + database +
            "' AND TABLE_NAME='" + table + "'")


def wait_query(query, expected):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if c.sql('target', query) == expected:
            return
        c.status()
        time.sleep(0.02)
    raise AssertionError('query did not reach ' + repr(expected) + ': ' + query)


def crash():
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=20)
    c.check('owned target killed', process.returncode, -signal.SIGKILL)
    for session in SESSIONS:
        session.close()


def recovered(label):
    c.start('target')
    c.enable()
    c.drain(label)
    c.check(label + ': journal cleared', c.sql('target', JOURNAL), [])
    c.check(label + ': no temporary name', c.sql('target', exists('cdc_test', 't_old')), ['0'])


def swap_with_rows():
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1 WHERE id=1; ' + SWAP +
          '; UPDATE cdc_test.t SET v=v+7 WHERE id=1; DELETE FROM cdc_test.u WHERE id=3; '
          'INSERT INTO cdc_test.u VALUES(3,33)')


def crash_before_swap():
    held = Session()
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.u LIMIT 1')
    swap_with_rows()
    wait_query(JOURNAL, ['0'])
    crash()
    recovered('swap prepared but not run')


def crash_after_swap():
    held = Session()
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.u LIMIT 1')
    swap_with_rows()
    wait_query(JOURNAL, ['0'])
    journal = Session()
    journal.execute('LOCK TABLES _duckdb_cdc.ddl_recovery WRITE')
    held.execute('ROLLBACK')
    wait_query(exists('_duckdb_cdc', 'rename_finished'), ['1'])
    crash()
    recovered('swap done but not recorded')


def crash_before_checkpoint():
    held = Session()
    held.execute('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    c.sql('source', SWAP)
    wait_query(JOURNAL, ['1'])
    crash()
    recovered('swap recorded before the checkpoint')


def ambiguous():
    held = Session()
    held.execute('START TRANSACTION; SELECT id FROM cdc_test.u LIMIT 1')
    c.sql('source', SWAP)
    wait_query(JOURNAL, ['0'])
    crash()
    c.start('target')
    before = c.snapshot('target')
    c.sql('target', 'RENAME TABLE _duckdb_cdc.rename_pending TO _duckdb_cdc.kept')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('lost service table stops the stream', 'ambiguous DDL recovery' in values['duckdb_cdc_error'])
    c.check('lost service table: rows kept', c.snapshot('target'), before)
    c.check('lost service table: journal kept', c.sql('target', JOURNAL), ['0'])
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('target', 'RENAME TABLE _duckdb_cdc.kept TO _duckdb_cdc.rename_pending')
    c.enable()
    c.drain('swap runs once the service table is back')


def refused_on_target():
    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'INSERT INTO cdc_test.w VALUES(1,5)')
    c.drain('third table', ('t', 'u', 'w'))
    c.sql('target', 'CREATE TABLE cdc_test.w_old(id INT PRIMARY KEY) ENGINE=DuckDB')
    before = c.snapshot('target', ('t', 'u', 'w'))
    c.sql('source', SWAP + ', cdc_test.w TO cdc_test.w_old')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('occupied name is reported', 'destination already exists' in values['duckdb_cdc_error'])
    c.check('no table moved', c.snapshot('target', ('t', 'u', 'w')), before)
    c.check('nothing journaled', c.sql('target', JOURNAL), [])
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('target', 'DROP TABLE cdc_test.w_old; '
          'CREATE TABLE cdc_test.w_child(id INT PRIMARY KEY, w INT, '
          'FOREIGN KEY(w) REFERENCES cdc_test.w(id)) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.wait_state('ERROR', allow_error=True)
    c.check('failure of a later rename undoes the earlier ones',
            c.snapshot('target', ('t', 'u', 'w')), before)
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('target', 'DROP TABLE cdc_test.w_child')
    c.enable()
    c.drain('swap runs after the obstacle is gone', ('t', 'u', 'w_old'))


def readers_see_tables():
    stop = threading.Event()
    problems, reads = [], []

    def read():
        while not stop.is_set():
            result = subprocess.run(c.client('target') + ['-e',
                                    'SELECT COUNT(*) FROM cdc_test.t; SELECT COUNT(*) FROM cdc_test.u'],
                                    capture_output=True, text=True, timeout=60)
            reads.append(1)
            if result.returncode:
                problems.append(result.stderr)

    threads = [threading.Thread(target=read) for _ in range(3)]
    for thread in threads:
        thread.start()
    try:
        for value in range(40):
            c.sql('source', SWAP + '; UPDATE cdc_test.t SET v=' + str(value) + ' WHERE id=2')
        c.drain('40 swaps under concurrent readers', timeout=120)
    finally:
        stop.set()
        for thread in threads:
            thread.join()
    c.check('readers ran', len(reads) > 0)
    c.check('readers never miss a table', problems, [])


def random_kills():
    rng = random.Random(20261222)
    done = threading.Event()
    failures = []

    def write():
        try:
            for value in range(150):
                c.sql('source', SWAP + '; UPDATE cdc_test.t SET v=v+1 WHERE id=1; '
                      'UPDATE cdc_test.u SET v=v+' + str(value) + ' WHERE id=2')
                time.sleep(0.05)
        except BaseException:
            failures.append(traceback.format_exc())
        finally:
            done.set()

    writer = threading.Thread(target=write)
    writer.start()
    kills = int(os.environ.get('DT_IT_SWAP_KILLS', '12'))
    try:
        for _ in range(kills):
            time.sleep(rng.uniform(0.2, 1.5))
            crash()
            c.start('target')
            c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
            try:
                c.wait_state('RUNNING')
            except RuntimeError as error:
                if 'DDL catalog mismatch' not in str(error):
                    raise
                c.SUMMARY['stopped_by_catalog_mismatch'] = True
                break
    finally:
        writer.join()
    c.check('source writer finished', failures, [])
    if c.SUMMARY.get('stopped_by_catalog_mismatch'):
        unfinished = c.sql('target', 'SELECT done,ddl FROM _duckdb_cdc.ddl_recovery')
        c.check('only an unfinished rename may stop the stream',
                [row.split('`')[0] for row in unfinished], ['0\tRENAME TABLE '])
        return
    c.drain('rows match after random kills', timeout=180)
    c.check('random kills: journal cleared', c.sql('target', JOURNAL), [])


def other_case_mode():
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE Orders(Id INT PRIMARY KEY, v INT); INSERT INTO Orders VALUES(1,1),(2,2); ALTER TABLE Orders ADD w INT DEFAULT 3; '
          'UPDATE Orders SET v=v+1; DELETE FROM Orders WHERE Id=2; CREATE TABLE Items(id INT PRIMARY KEY); INSERT INTO Items VALUES(1); '
          'RENAME TABLE Orders TO Old, Items TO Orders; INSERT INTO Orders VALUES(2); INSERT INTO Old VALUES(3,3,3); DROP TABLE Orders; '
          'CREATE TABLE P(id INT PRIMARY KEY); CREATE TABLE K(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES P(id) ON DELETE CASCADE); '
          'INSERT INTO P VALUES(1),(2); INSERT INTO K VALUES(1,1),(2,2); DELETE FROM P WHERE id=1; INSERT INTO t VALUES(80,80)')
    c.drain('the source distinguishes letter case', ('t', 'u'))
    for table in ('Old', 'P', 'K'):
        rows = f'SELECT * FROM cdc_test.{table} ORDER BY id'
        c.check('rows of ' + table, c.sql('target', rows), c.sql('source', rows))
    c.check('the log warns', 'the source distinguishes letter case' in c.log_text())
    before = c.snapshot('target')
    c.sql('source', 'CREATE TABLE cdc_test.T(id INT PRIMARY KEY,v INT) ENGINE=InnoDB; INSERT INTO cdc_test.T VALUES(1,1); TRUNCATE TABLE cdc_test.T')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('two names that become one', 'use one spelling' in values['duckdb_cdc_error'])
    c.check('the first table is not touched', c.snapshot('target'), before)


def other_spelling():
    before = c.snapshot('target')
    c.sql('source', os.environ['DT_IT_OTHER_SPELLING'])
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a name in another spelling', 'use one spelling' in values['duckdb_cdc_error'])
    c.check('no table is touched', c.snapshot('target'), before)


def letter_case():
    for node in ('source', 'target'):
        c.check(node + ' folds names', c.sql(node, 'SELECT @@lower_case_table_names'), ['1'])
    steps = [('create', 'CREATE TABLE W1(id INT PRIMARY KEY,v INT) ENGINE=InnoDB; INSERT INTO w1 VALUES(1,1)', 'w1'),
             ('add a column', 'ALTER TABLE W1 ADD COLUMN z INT DEFAULT 4; INSERT INTO W1 VALUES(2,2,2)', 'w1'),
             ('truncate', 'TRUNCATE TABLE W1; INSERT INTO w1 VALUES(3,3,3)', 'w1'),
             ('rename', 'RENAME TABLE w1 TO W2; INSERT INTO w2 VALUES(4,4,4)', 'w2'),
             ('another case of the database', 'ALTER TABLE CDC_TEST.w2 ADD COLUMN y INT DEFAULT 1', 'w2'),
             ('swap', 'RENAME TABLE t TO T_old, U TO T, t_OLD TO u; INSERT INTO t VALUES(70,70)', 'w2'),
             ('drop', 'DROP TABLE W2; INSERT INTO T VALUES(71,71)', None)]
    for name, query, table in steps:
        c.sql('source', 'USE cdc_test; ' + query)
        c.drain('names in different letter case: ' + name, ('t', 'u') + ((table,) if table else ()))


def main():
    c.setup()
    if sys.argv[1:] == ['othercase']:
        other_case_mode()
        return
    if sys.argv[1:] == ['otherspelling']:
        other_spelling()
        return
    c.enable()
    c.drain('initial drain')
    if sys.argv[1:] == ['lettercase']:
        letter_case()
        return
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1; UPDATE cdc_test.u SET v=v+1')
    swap_with_rows()
    c.drain('swap between row changes')
    c.sql('source', 'RENAME TABLE cdc_test.t TO cdc_test.t_old, cdc_test.u TO cdc_test.t; '
          'INSERT INTO cdc_test.t VALUES(50,50); INSERT INTO cdc_test.t_old VALUES(51,51); '
          'RENAME TABLE cdc_test.t_old TO cdc_test.u')
    c.drain('chain takes the name just given up')
    crash_before_swap()
    crash_after_swap()
    crash_before_checkpoint()
    ambiguous()
    refused_on_target()
    readers_see_tables()
    random_kills()


if __name__ == '__main__':
    code = 0
    try:
        main()
        c.SUMMARY['status'] = 'pass'
    except BaseException:
        code = 1
        c.SUMMARY['status'] = 'fail'
        c.SUMMARY['traceback'] = traceback.format_exc()
        print(c.SUMMARY['traceback'])
    finally:
        for close in ([lambda node=node: c.stop(node) for node in list(c.SERVERS)] +
                      [session.close for session in SESSIONS] + [handle.close for handle in c.HANDLES]):
            try:
                close()
            except BaseException:
                code = 1
                c.SUMMARY['status'] = 'fail'
                c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
        (c.ROOT / 'rename-swap-summary.json').write_text(json.dumps(c.SUMMARY, indent=2))
        print(json.dumps({'status': c.SUMMARY['status'], 'checks': len(c.SUMMARY['checks']),
                          'artifacts': str(c.ROOT)}))
    if len(sys.argv) == 1:
        for scenario, source_mode, query in (
                ('lettercase', '1', ''), ('othercase', '0', ''),
                ('otherspelling', '0', 'DROP TABLE IF EXISTS cdc_test.T'),
                ('otherspelling', '0', 'RENAME TABLE IF EXISTS cdc_test.T TO cdc_test.x'),
                ('otherspelling', '0', 'CREATE DATABASE CDC_test; DROP DATABASE CDC_test'),
                ('otherspelling', '0', 'CREATE TABLE cdc_test.T(id INT PRIMARY KEY); DROP TABLE cdc_test.T')):
            if code == 0:
                code = subprocess.run([sys.executable, '-B', __file__, scenario], env=dict(
                    os.environ, CDC_TEST_SOURCE_CASE_MODE=source_mode, CDC_TEST_TARGET_CASE_MODE='1', DT_IT_OTHER_SPELLING=query)).returncode
    raise SystemExit(code)
