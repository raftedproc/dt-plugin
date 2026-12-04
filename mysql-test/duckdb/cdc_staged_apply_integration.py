import json
import os
from pathlib import Path
import re
import queue
import signal
import subprocess
import sys
import threading
import time
import traceback

import cdc_plugin_integration as c


SCENARIO = sys.argv[1] if len(sys.argv) > 1 else ''
STAGED = ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
          '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1048576',
          '--duckdb-cdc-batch-timeout-ms=300']
EXTRA = {'rows': STAGED, 'ddl': STAGED, 'bypass': STAGED + ['--duckdb-dml-in-batch=OFF'],
         'compact': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                              '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                              '--duckdb-allow-run-in-duckdb=ON'],
         'plans': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=100'],
         'clash': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                            '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                            '--duckdb-allow-run-in-duckdb=ON'],
         'backoff': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                              '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                              '--duckdb-allow-run-in-duckdb=ON'],
         'filtered': STAGED,
         'minimal': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                     '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=100'],
         'phase': STAGED,
         'leftover': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'snapshot': STAGED + ['--binlog-format=MIXED', '--duckdb-cdc-checkpoint-wal-bytes=65536',
                              '--duckdb-allow-run-in-duckdb=ON'],
         'snapshotdirect': ['--duckdb-cdc-inject-workers=1', '--duckdb-cdc-apply-pipeline=ON',
                            '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1048576',
                            '--duckdb-cdc-batch-timeout-ms=300', '--duckdb-dml-in-batch=OFF',
                            '--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-allow-run-in-duckdb=ON'],
         'holder': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-allow-run-in-duckdb=ON'],
         'holderreader': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-allow-run-in-duckdb=ON'],
         'holderrace': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-allow-run-in-duckdb=ON'],
         'holderfail': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-allow-run-in-duckdb=ON'],
         'logfail': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'selftest': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'selftestfail': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'window': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                    '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1024',
                    '--duckdb-cdc-batch-timeout-ms=1', '--duckdb-allow-run-in-duckdb=ON'],
         'race': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'compactkill': STAGED + ['--duckdb-allow-run-in-duckdb=ON'],
         'bound': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1024',
                   '--duckdb-cdc-batch-timeout-ms=1', '--duckdb-allow-run-in-duckdb=ON']}
base_start = c.start


def staged_start(node, extra=None):
    if node == 'target' and extra is not None:
        extra = extra + EXTRA[SCENARIO]
    return base_start(node, extra)


c.start = staged_start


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
        marker = 'staged_lock_' + str(self.count)
        self.proc.stdin.write(sql + "; SELECT '" + marker + "';\n")
        self.proc.stdin.flush()
        output = []
        while True:
            line = self.lines.get(timeout=15)
            if line is None or line.startswith('ERROR '):
                raise RuntimeError('lock session failed: ' + repr(line))
            if line == marker:
                return output
            output.append(line)

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)


def wait_query(query, expected):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if c.sql('target', query) == expected:
            return
        c.status()
        time.sleep(0.02)
    raise AssertionError('query did not reach ' + repr(expected) + ': ' + query)


def rows():
    c.setup()
    c.enable()
    c.drain('initial drain')
    for round in range(3):
        c.disable()
        low = 1000 + round * 100
        values = ','.join('(' + str(low + i) + ',' + str(i) + ')' for i in range(40))
        c.sql('source', 'USE cdc_test; START TRANSACTION; '
              'INSERT INTO t VALUES' + values + '; '
              'UPDATE t SET v=v+1000 WHERE id>=' + str(low) + ' ORDER BY id DESC; '
              'INSERT INTO u VALUES' + values + '; '
              'DELETE FROM u WHERE id>=' + str(low) + ' AND id<' + str(low + 30) +
              ' ORDER BY id DESC; COMMIT')
        c.enable()
        c.drain('insert then update or delete of the same keys in one slice, round ' + str(round))


def ddl():
    c.setup()
    c.enable()
    c.drain('initial drain')
    held = Session()
    try:
        held.execute('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
        c.sql('source', 'ALTER TABLE cdc_test.t ADD COLUMN w INT NULL')
        wait_query('SELECT done FROM _duckdb_cdc.ddl_recovery', ['1'])
        process = c.SERVERS.pop('target')
        process.kill()
        process.wait(timeout=10)
        c.check('target killed inside the DDL', process.returncode, -signal.SIGKILL)
    finally:
        held.close()
    c.start('target')
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(500,5,7)')
    c.drain('staged apply after recovered DDL')
    c.check('DDL journal removed', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])


def bypass():
    c.setup()
    c.enable()
    c.drain('initial drain')
    for round in range(3):
        c.disable()
        work = ['USE cdc_test']
        for i in range(150):
            work.append('UPDATE t SET v=v+1 WHERE id=1; UPDATE u SET v=v+1 WHERE id=' + str(1 + i % 3))
        c.sql('source', '; '.join(work))
        c.enable()
        c.drain('staged apply with duckdb_dml_in_batch=OFF, round ' + str(round))


def table_oids():
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT table_name, table_oid FROM duckdb_tables() "
                            "WHERE schema_name = ''cdc_test'' ORDER BY table_name')"))
    rows = text.replace('\\t', '\t').replace('\\n', '\n').split('\n')
    oids = {}
    for row in rows:
        fields = row.split('\t')
        if len(fields) >= 2 and fields[1].isdigit():
            oids[fields[0]] = fields[1]
    return oids


def compact():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.s(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.`p(x`(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    for low in range(1, 2001, 100):
        values = ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 100))
        c.sql('source', 'INSERT INTO cdc_test.s VALUES' + values + '; INSERT INTO cdc_test.`p(x` VALUES' + values)
    tables = ('t', 'u', 's', 'p(x')
    c.drain('static and churned tables created', tables)
    before = table_oids()
    c.check('catalog lists the new tables', 's' in before and 'p(x' in before)
    for round in range(12):
        for low in range(1, 1501, 100):
            c.sql('source', 'UPDATE cdc_test.`p(x` SET v=v+1 WHERE id>=' + str(low) + ' AND id<' + str(low + 100))
        c.drain('churn round ' + str(round), tables)
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline and int(c.status()['duckdb_cdc_vacuum_checkpoints']) < 2:
        c.sql('source', 'UPDATE cdc_test.`p(x` SET v=v+1 WHERE id<=100')
        time.sleep(0.5)
    c.drain('after compaction', tables)
    after = table_oids()
    values = c.status()
    c.check('compactions ran', int(values['duckdb_cdc_vacuum_checkpoints']) >= 2)
    c.check('no compaction failed', values['duckdb_cdc_vacuum_checkpoint_failures'], '0')
    c.check('churned table with a parenthesis in its name was compacted', after['p(x'] != before['p(x'])
    c.check('static table was not compacted', after['s'], before['s'])


def plans():
    c.setup()
    c.enable()
    c.drain('initial drain')
    for i in range(300):
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(' + str(5000 + i) + ',' + str(i) + '); FLUSH NO_WRITE_TO_BINLOG TABLES')
    c.drain('native decode across 300 table ids')
    values = c.status()
    c.check('native decode used', int(values['duckdb_cdc_native_batches']) > 0)


def clash():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.p(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.q(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    for low in range(1, 1001, 100):
        values = ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 100))
        c.sql('source', 'INSERT INTO cdc_test.p VALUES' + values + '; INSERT INTO cdc_test.q VALUES' + values)
    tables = ('t', 'u', 'p', 'q')
    c.drain('parent and plain tables created', tables)
    c.sql('target', "SELECT run_in_duckdb('CREATE TABLE cdc_test.p__cdc_compact AS SELECT 7 AS i')")
    before = table_oids()
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline and int(c.status()['duckdb_cdc_vacuum_checkpoints']) < 6:
        for low in range(1, 1001, 100):
            c.sql('source', 'UPDATE cdc_test.p SET v=v+1 WHERE id>=' + str(low) + ' AND id<' + str(low + 100))
        c.sql('source', 'UPDATE cdc_test.q SET v=v+1 WHERE id<=500')
        c.drain('churn', tables)
    after = table_oids()
    values = c.status()
    c.check('compactions ran', int(values['duckdb_cdc_vacuum_checkpoints']) >= 6)
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''keep='' || i FROM cdc_test.p__cdc_compact')"))
    c.check('user table named like the compaction copy survives', re.search(r'keep=(\d+)', text).group(1), '7')
    c.check('table with a clashing name is not compacted', after['p'], before['p'])
    c.check('other table compacted', after['q'] != before['q'])


def backoff():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.p(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.q(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    for low in range(1, 1001, 100):
        values = ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 100))
        c.sql('source', 'INSERT INTO cdc_test.p VALUES' + values + '; INSERT INTO cdc_test.q VALUES' + values)
    tables = ('t', 'u', 'p', 'q')
    c.drain('parent and plain tables created', tables)
    c.sql('target', "SELECT run_in_duckdb('CREATE VIEW cdc_test.p__cdc_compact AS SELECT 1 AS i')")
    before = table_oids()
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline and int(c.status()['duckdb_cdc_vacuum_checkpoints']) < 10:
        for low in range(1, 1001, 100):
            c.sql('source', 'UPDATE cdc_test.p SET v=v+1 WHERE id>=' + str(low) + ' AND id<' + str(low + 100))
        c.sql('source', 'UPDATE cdc_test.q SET v=v+1 WHERE id<=500')
        c.drain('churn', tables)
    after = table_oids()
    values = c.status()
    c.check('compactions ran', int(values['duckdb_cdc_vacuum_checkpoints']) >= 10)
    c.check('swap of the blocked table failed', int(values['duckdb_cdc_vacuum_checkpoint_failures']) >= 1)
    c.check('failed table is not retried every time',
            int(values['duckdb_cdc_vacuum_checkpoint_failures']) * 2 <= int(values['duckdb_cdc_vacuum_checkpoints']))
    c.check('other table compacted while the blocked one keeps failing', after['q'] != before['q'])


def filtered():
    c.setup()
    c.check('compaction table size cap is on by default',
            c.sql('target', 'SELECT @@global.duckdb_cdc_vacuum_max_table_rows'), ['20000000'])
    c.stop('target')
    c.COMMANDS['target'] = [arg for arg in c.COMMANDS['target'] if not arg.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'] += ['--duckdb-cdc-include-tables=cdc_test.t', '--duckdb-cdc-checkpoint-wal-bytes=65536',
                             '--duckdb-cdc-vacuum-swap=ON', '--duckdb-cdc-vacuum-every=2']
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('vacuum swap with include_tables rejected', 'vacuum_swap' in values.get('duckdb_cdc_error', ''))


def minimal():
    c.setup()
    c.enable()
    c.drain('initial drain')
    before = c.status()
    c.sql('source', 'SET SESSION binlog_row_image=MINIMAL; DELETE FROM cdc_test.t WHERE id=2; '
          'DELETE FROM cdc_test.u WHERE id=3')
    c.drain('minimal row image deletes')
    values = c.status()
    c.check('partial row image sent to the server path',
            int(values['duckdb_cdc_native_fallbacks']) > int(before['duckdb_cdc_native_fallbacks']))
    c.sql('source', 'SET SESSION binlog_row_image=MINIMAL; UPDATE cdc_test.t SET v=v+1 WHERE id=1')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('partial after-image of an UPDATE is rejected on the server path', values['duckdb_cdc_state'], 'ERROR')


def phase():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=ON')
    c.sql('target', 'DELETE FROM _duckdb_cdc.checkpoints')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(900,9)')
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('committer phase is reset after a failed flush', values['duckdb_cdc_committer_phase'], 'IDLE')


def stage_tables():
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''stage='' || count(*) FROM duckdb_tables() "
                                      "WHERE database_name = ''cdc_stage''')"))
    return int(re.search(r'stage=(\d+)', text).group(1))


def leftover():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', 'ALTER TABLE cdc_test.u MODIFY v VARCHAR(10) NOT NULL')
    c.disable()
    values = ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(100, 300))
    c.sql('source', 'INSERT INTO cdc_test.t VALUES' + values + '; INSERT INTO cdc_test.u VALUES(100,100)')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.wait_state('ERROR', allow_error=True)
    c.check('stage tables dropped after an applier failure', stage_tables(), 0)


def plain_checkpoint():
    for _ in range(25):
        result = c.run(c.client('target') + ['-e', "SELECT run_in_duckdb('CHECKPOINT')"])
        if result.returncode == 0 and 'Error' not in result.stdout:
            return True
        c.SUMMARY['checkpoint_error'] = result.stdout + result.stderr
        time.sleep(0.2)
    return False


def snapshot():
    c.setup()
    c.enable()
    c.drain('initial drain')
    reader = Session()
    try:
        seen = reader.execute('BEGIN; SELECT SUM(v), COUNT(*) FROM cdc_test.t')
        before = c.status()
        deadline = time.monotonic() + 240
        key = 20000
        while time.monotonic() < deadline and int(c.status()['duckdb_cdc_background_checkpoints']) < \
                int(before['duckdb_cdc_background_checkpoints']) + 3:
            for _ in range(3):
                values = ','.join('(' + str(key + i) + ',' + str(i) + ')' for i in range(300))
                c.sql('source', 'INSERT INTO cdc_test.t VALUES' + values)
                c.sql('source', 'UPDATE cdc_test.t SET v=v+1 WHERE id>=' + str(key))
                key += 300
            c.drain('flushes while a snapshot is open')
        c.check('plain CHECKPOINT succeeds while a snapshot is open', plain_checkpoint())
        values = c.status()
        c.check('background checkpoints ran while a snapshot was open',
                int(values['duckdb_cdc_background_checkpoints']) >= int(before['duckdb_cdc_background_checkpoints']) + 3)
        c.check('reader still sees its snapshot', reader.execute('SELECT SUM(v), COUNT(*) FROM cdc_test.t'), seen)
        c.check('snapshot is older than the flushes', c.sql('target', 'SELECT SUM(v), COUNT(*) FROM cdc_test.t') != seen)
        c.check('no background checkpoint failed while a snapshot was open',
                values['duckdb_cdc_background_checkpoint_failures'], before['duckdb_cdc_background_checkpoint_failures'])
        reader.execute('COMMIT')
    finally:
        reader.close()


def position_rows():
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''rows='' || coalesce(sum(\"count\"), 0) "
                                      "FROM pragma_storage_info(''_duckdb_cdc.checkpoints'') "
                                      "WHERE column_id = 0 AND segment_type <> ''VALIDITY''')"))
    return int(re.search(r'rows=(\d+)', text).group(1))


def flushes(first, count):
    c.disable()
    c.sql('source', '; '.join("INSERT INTO cdc_test.w VALUES(" + str(first + i) + ", REPEAT('x', 1200))"
                              for i in range(count)))
    c.enable()
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        values = c.status()
        if values['duckdb_cdc_received'] == values['duckdb_cdc_applied'] and \
                values.get('duckdb_cdc_buffered_records', '0') == '0' and int(values['duckdb_cdc_received']) > 0:
            break
        time.sleep(0.5)
    c.drain('one flush per source transaction', ('t', 'u', 'w'))


def bound():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, pad VARCHAR(1500) NOT NULL) ENGINE=InnoDB')
    c.drain('table created', ('t', 'u', 'w'))
    flushes(1, 1300)
    values = c.status()
    c.check('one flush per source transaction', int(values['duckdb_cdc_flushes']) >= 1300)
    c.check('position table compacted at start and after 1024 writes', int(values['duckdb_cdc_position_compactions']) >= 2)
    c.check('no compaction failed', values['duckdb_cdc_position_compaction_failures'], '0')
    c.check('position table stays small', position_rows() <= 1100)
    reader = Session()
    try:
        reader.execute('BEGIN; SELECT COUNT(*) FROM cdc_test.t')
        held = c.status()
        flushes(10000, 1100)
        values = c.status()
        c.check('no compaction while an older snapshot is open',
                values['duckdb_cdc_position_compactions'], held['duckdb_cdc_position_compactions'])
        c.check('compaction skipped while an older snapshot is open',
                int(values['duckdb_cdc_position_compaction_skips']) > int(held['duckdb_cdc_position_compaction_skips']))
        reader.execute('COMMIT')
    finally:
        reader.close()
    flushes(20000, 20)
    values = c.status()
    c.check('compaction resumes once the snapshot is closed',
            int(values['duckdb_cdc_position_compactions']) > int(held['duckdb_cdc_position_compactions']))
    c.check('position table small again', position_rows() <= 64)
    c.check('no compaction failed', values['duckdb_cdc_position_compaction_failures'], '0')


def pause_compaction():
    path = c.ROOT / 'compact.pause'
    path.write_text('')
    os.environ['DUCKDB_CDC_TEST_COMPACT_PAUSE'] = str(path)
    c.setup()
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(100,1)')
    reached = Path(str(path) + '.reached')
    deadline = time.monotonic() + 30
    while not reached.exists():
        if time.monotonic() > deadline:
            raise AssertionError('position compaction did not start')
        time.sleep(0.05)
    return path


def race():
    path = pause_compaction()
    reader = Session()
    try:
        reader.execute('BEGIN; SELECT COUNT(*) FROM cdc_test.t')
        path.unlink()
        c.drain('flush after the paused compaction')
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(101,1)')
        c.drain('second flush publishes the counters')
        values = c.status()
        c.check('plain CHECKPOINT succeeds after the skipped compaction', plain_checkpoint())
        c.check('compaction skipped when a reader started during it',
                int(values['duckdb_cdc_position_compaction_skips']) >= 1)
        c.check('compaction not committed', values['duckdb_cdc_position_compactions'], '0')
        reader.execute('COMMIT')
    finally:
        reader.close()


def compactkill():
    path = pause_compaction()
    query = 'SELECT sequence, file, position FROM _duckdb_cdc.checkpoints'
    before = c.sql('target', query)
    c.check('one position row before the kill', len(before), 1)
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)
    c.check('target killed inside the position compaction', process.returncode, -signal.SIGKILL)
    path.unlink()
    c.start('target')
    c.check('position row unchanged after recovery', c.sql('target', query), before)
    c.check('exactly one position row after recovery',
            c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.checkpoints'), ['1'])
    leftover = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''copies='' || count(*) FROM duckdb_tables() "
                                         "WHERE table_name = ''checkpoints__cdc_compact''')"))
    c.check('no compaction copy left behind', 'copies=0' in leftover)
    c.enable()
    c.drain('CDC resumed after the kill')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(101,1)')
    c.drain('second flush publishes the counters')
    values = c.status()
    c.check('position table compacted after recovery', int(values['duckdb_cdc_position_compactions']) >= 1)
    c.check('no compaction failed', values['duckdb_cdc_position_compaction_failures'], '0')


def checkpoint_flushes(key, count):
    start = int(c.status()['duckdb_cdc_background_checkpoints'])
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline and int(c.status()['duckdb_cdc_background_checkpoints']) < start + count:
        values = ','.join('(' + str(key + i) + ',' + str(i) + ')' for i in range(300))
        c.sql('source', 'INSERT INTO cdc_test.t VALUES' + values)
        key += 300
        c.drain('flush while the holder table is missing')
    return key


def holder_tables():
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''holders='' || count(*) FROM duckdb_tables() "
                                      "WHERE table_name = ''cdc_checkpoint_holder''')"))
    return int(re.search(r'holders=(\d+)', text).group(1))


def holder():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', "SELECT run_in_duckdb('DROP TABLE main.cdc_checkpoint_holder')")
    before = c.status()
    checkpoint_flushes(40000, 2)
    values = c.status()
    c.check('background checkpoints ran after the holder table was dropped',
            int(values['duckdb_cdc_background_checkpoints']) >= int(before['duckdb_cdc_background_checkpoints']) + 2)
    c.check('no background checkpoint failed', values['duckdb_cdc_background_checkpoint_failures'],
            before['duckdb_cdc_background_checkpoint_failures'])
    c.check('holder table created again', holder_tables(), 1)


def holderreader():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', "SELECT run_in_duckdb('DROP TABLE main.cdc_checkpoint_holder')")
    reader = Session()
    try:
        reader.execute('BEGIN; SELECT COUNT(*) FROM cdc_test.t')
        before = c.status()
        key = checkpoint_flushes(40000, 2)
        values = c.status()
        c.check('background checkpoints ran with a reader and no holder table',
                int(values['duckdb_cdc_background_checkpoints']) >= int(before['duckdb_cdc_background_checkpoints']) + 2)
        c.check('no background checkpoint failed with a reader and no holder table',
                values['duckdb_cdc_background_checkpoint_failures'], before['duckdb_cdc_background_checkpoint_failures'])
        c.check('holder table not created while a reader is open', holder_tables(), 0)
        reader.execute('COMMIT')
    finally:
        reader.close()
    checkpoint_flushes(key, 2)
    values = c.status()
    c.check('holder table created once the reader is gone', holder_tables(), 1)
    c.check('no background checkpoint failed afterwards',
            values['duckdb_cdc_background_checkpoint_failures'], before['duckdb_cdc_background_checkpoint_failures'])


def holderrace():
    path = c.ROOT / 'holder.pause'
    os.environ['DUCKDB_CDC_TEST_HOLDER_PAUSE'] = str(path)
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', "SELECT run_in_duckdb('DROP TABLE main.cdc_checkpoint_holder')")
    path.write_text('')
    reached = Path(str(path) + '.reached')
    key = 40000
    deadline = time.monotonic() + 90
    while not reached.exists():
        if time.monotonic() > deadline:
            raise AssertionError('holder creation did not start')
        values = ','.join('(' + str(key + i) + ',' + str(i) + ')' for i in range(300))
        c.sql('source', 'INSERT INTO cdc_test.t VALUES' + values)
        key += 300
        c.drain('flush while the holder creation is paused')
    reader = Session()
    try:
        reader.execute('BEGIN; SELECT COUNT(*) FROM cdc_test.t')
        before = c.status()
        path.unlink()
        key = checkpoint_flushes(key, 2)
        values = c.status()
        c.check('background checkpoints ran after a reader started during the holder creation',
                int(values['duckdb_cdc_background_checkpoints']) >= int(before['duckdb_cdc_background_checkpoints']) + 2)
        c.check('no background checkpoint failed after a reader started during the holder creation',
                values['duckdb_cdc_background_checkpoint_failures'], before['duckdb_cdc_background_checkpoint_failures'])
        c.check('holder table not committed while the reader is open', holder_tables(), 0)
        reader.execute('COMMIT')
    finally:
        reader.close()
    checkpoint_flushes(key, 2)
    values = c.status()
    c.check('holder table created once the reader is gone', holder_tables(), 1)
    c.check('no background checkpoint failed afterwards',
            values['duckdb_cdc_background_checkpoint_failures'], before['duckdb_cdc_background_checkpoint_failures'])


def wal_bytes():
    return max([p.stat().st_size for p in (c.ROOT / 'target').rglob('*.wal')] or [0])


def holderfail():
    os.environ['DUCKDB_CDC_TEST_HOLDER_FAIL'] = '1'
    c.setup()
    c.enable()
    c.drain('initial drain')
    before = c.status()
    checkpoint_flushes(40000, 2)
    values = c.status()
    failures = int(values['duckdb_cdc_background_checkpoint_failures']) - int(before['duckdb_cdc_background_checkpoint_failures'])
    c.check('holder failures counted', failures >= 2)
    deadline = time.monotonic() + 30
    while wal_bytes() >= 65536 and time.monotonic() < deadline:
        time.sleep(0.5)
    c.SUMMARY['wal_bytes_after'] = wal_bytes()
    c.check('CHECKPOINT ran without the holder table', wal_bytes() < 65536)
    log = (c.ROOT / 'target.err').read_text()
    c.check('holder failure logged', 'injected holder failure' in log)


def selftest():
    c.setup()
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(100,1)')
    c.drain('first flush tries the compaction')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(101,1)')
    c.drain('second flush publishes the counters')
    values = c.status()
    c.check('compaction ran', int(values['duckdb_cdc_position_compactions']) >= 1)
    c.check('no compaction failed', values['duckdb_cdc_position_compaction_failures'], '0')
    c.check('no self-test failure logged', 'does not work' not in (c.ROOT / 'target.err').read_text())


def selftestfail():
    os.environ['DUCKDB_CDC_TEST_SELFTEST_FAIL'] = '1'
    c.setup()
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(100,1)')
    c.drain('first flush tries the compaction')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(101,1)')
    c.drain('second flush publishes the counters')
    values = c.status()
    c.check('compaction disabled', values['duckdb_cdc_position_compactions'], '0')
    c.check('disabled compaction counted as failure', int(values['duckdb_cdc_position_compaction_failures']) >= 1)
    log = (c.ROOT / 'target.err').read_text()
    c.check('self-test failure logged', 'the compaction is disabled' in log)


def window():
    os.environ['DUCKDB_CDC_TEST_COMPACT_WRITES'] = '64'
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, pad VARCHAR(1500) NOT NULL) ENGINE=InnoDB')
    c.drain('table created', ('t', 'u', 'w'))
    flushes(1, 1300)
    values = c.status()
    c.check('no compaction failed', values['duckdb_cdc_position_compaction_failures'], '0')
    log = (c.ROOT / 'target.err').read_text()
    times = sorted(int(x) for x in re.findall(r'commit window (\d+) us', log))
    c.SUMMARY['commit_window_us'] = times
    c.check('compactions committed', len(times) >= 5)


def logfail():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('target', "SELECT run_in_duckdb('CREATE TABLE _duckdb_cdc.checkpoints__cdc_compact(i INT)')")
    for round in range(3):
        c.disable()
        c.enable()
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(' + str(500 + round) + ',1)')
        c.drain('first flush of a new applier tries the compaction, round ' + str(round))
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(' + str(600 + round) + ',1)')
        c.drain('second flush publishes the counters, round ' + str(round))
    values = c.status()
    c.check('compaction failures counted', int(values['duckdb_cdc_position_compaction_failures']) >= 3)
    log = (c.ROOT / 'target.err').read_text()
    logged = log.count('compaction of the CDC position table failed')
    c.check('failure logged, at most once per round', 1 <= logged <= 3)


def run(name):
    global SCENARIO
    SCENARIO = name
    try:
        {'rows': rows, 'ddl': ddl, 'bypass': bypass, 'compact': compact, 'plans': plans, 'clash': clash,
         'backoff': backoff, 'filtered': filtered, 'minimal': minimal, 'phase': phase,
         'leftover': leftover, 'snapshot': snapshot, 'snapshotdirect': snapshot,
         'bound': bound, 'race': race, 'compactkill': compactkill, 'holder': holder, 'holderreader': holderreader,
         'holderrace': holderrace, 'holderfail': holderfail,
         'selftest': selftest, 'selftestfail': selftestfail, 'window': window, 'logfail': logfail}[name]()
        c.SUMMARY['status'] = 'pass'
    except BaseException as error:
        c.SUMMARY['status'] = 'fail'
        c.SUMMARY['error'] = repr(error)
        c.SUMMARY['traceback'] = traceback.format_exc()
    finally:
        for node in list(c.SERVERS):
            process = c.SERVERS[node]
            if process.poll() is None:
                process.send_signal(signal.SIGTERM)
                try:
                    process.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        for handle in c.HANDLES:
            handle.close()
        (c.ROOT / ('staged-' + name + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=2))
    print(json.dumps({'scenario': name, 'status': c.SUMMARY['status'],
                      'checks': len(c.SUMMARY['checks']), 'error': c.SUMMARY.get('error'),
                      'artifacts': str(c.ROOT)}), flush=True)
    return c.SUMMARY['status'] == 'pass'


if __name__ == '__main__':
    if SCENARIO:
        sys.exit(0 if run(SCENARIO) else 1)
    results = [subprocess.run([sys.executable, '-B', __file__, name]).returncode
               for name in ('rows', 'ddl', 'bypass', 'compact', 'plans', 'clash', 'backoff', 'filtered',
                            'minimal', 'phase', 'leftover', 'snapshot', 'snapshotdirect', 'bound', 'race', 'compactkill', 'holder', 'holderreader', 'holderrace', 'holderfail', 'selftest', 'selftestfail', 'window', 'logfail')]
    sys.exit(1 if any(results) else 0)
