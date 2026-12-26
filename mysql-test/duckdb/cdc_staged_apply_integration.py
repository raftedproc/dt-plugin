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
                              '--loose-duckdb-allow-run-in-duckdb=ON'],
         'compactspace': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                                   '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                                   '--loose-duckdb-allow-run-in-duckdb=ON', '--max-allowed-packet=67108864'],
         'plans': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=100'],
         'clash': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                            '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                            '--loose-duckdb-allow-run-in-duckdb=ON'],
         'backoff': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                              '--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-vacuum-min-dead-percent=20',
                              '--loose-duckdb-allow-run-in-duckdb=ON'],
         'filtered': STAGED,
         'minimal': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                     '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=100'],
         'phase': STAGED,
         'leftover': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'snapshot': STAGED + ['--binlog-format=MIXED', '--duckdb-cdc-checkpoint-wal-bytes=65536',
                              '--loose-duckdb-allow-run-in-duckdb=ON'],
         'snapshotdirect': ['--duckdb-cdc-inject-workers=1', '--duckdb-cdc-apply-pipeline=ON',
                            '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1048576',
                            '--duckdb-cdc-batch-timeout-ms=300', '--duckdb-dml-in-batch=OFF',
                            '--duckdb-cdc-checkpoint-wal-bytes=65536', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'holder': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'holderreader': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'holderrace': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'holderfail': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'logfail': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'selftest': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'selftestfail': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'window': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                    '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1024',
                    '--duckdb-cdc-batch-timeout-ms=1', '--loose-duckdb-allow-run-in-duckdb=ON'],
         'online': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                             '--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-vacuum-min-dead-percent=20',
                             '--duckdb-cdc-vacuum-online=ON', '--loose-duckdb-allow-run-in-duckdb=ON',
                             '--max-allowed-packet=16777216'],
         'onlinekill_copy': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                             '--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-vacuum-min-dead-percent=20',
                             '--duckdb-cdc-vacuum-online=ON', '--loose-duckdb-allow-run-in-duckdb=ON',
                             '--max-allowed-packet=16777216'],
         'onlinekill_catchup': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                             '--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-vacuum-min-dead-percent=20',
                             '--duckdb-cdc-vacuum-online=ON', '--loose-duckdb-allow-run-in-duckdb=ON',
                             '--max-allowed-packet=16777216'],
         'onlinekill_swap': STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                             '--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-vacuum-min-dead-percent=20',
                             '--duckdb-cdc-vacuum-online=ON', '--loose-duckdb-allow-run-in-duckdb=ON',
                             '--max-allowed-packet=16777216'],
         'accumulate': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                        '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=65536',
                        '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=4096',
                        '--duckdb-cdc-batch-timeout-ms=1'],
         'mixed': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=1048576',
                   '--duckdb-cdc-batch-timeout-ms=300'],
         'nativekeys': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                        '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=1048576',
                        '--duckdb-cdc-batch-timeout-ms=300', '--max-allowed-packet=16777216'],
         'textkeys': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                      '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=1048576',
                      '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=2048',
                      '--duckdb-cdc-batch-timeout-ms=1', '--max-allowed-packet=16777216'],
         'batchkeys': ['--duckdb-cdc-inject-workers=1'],
         'namedkeys': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                       '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=1048576',
                       '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=2048',
                       '--duckdb-cdc-batch-timeout-ms=1', '--max-allowed-packet=16777216'],
         'fknative': ['--duckdb-cdc-inject-workers=1', '--duckdb-cdc-apply-pipeline=ON',
                      '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=300'],
         'fkbinlog': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                      '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-timeout-ms=300'],
         'fkstage': ['--duckdb-cdc-inject-workers=1', '--duckdb-cdc-apply-pipeline=ON',
                     '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-timeout-ms=300',
                     '--loose-duckdb-allow-run-in-duckdb=ON'],
         'mergefail': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                       '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-timeout-ms=300',
                       '--loose-duckdb-allow-run-in-duckdb=ON'],
         'rowsnopipeline': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-native-decode=ON',
                            '--duckdb-cdc-batch-timeout-ms=300'],
         'accumulatenative': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                              '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=65536',
                              '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=4096',
                              '--duckdb-cdc-batch-timeout-ms=1'],
         'flip': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                  '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=1048576',
                  '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=2048',
                  '--duckdb-cdc-batch-timeout-ms=1'],
         'workerfail': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                        '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-timeout-ms=300',
                        '--loose-duckdb-allow-run-in-duckdb=ON'],
         'race': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'compactkill': STAGED + ['--loose-duckdb-allow-run-in-duckdb=ON'],
         'bound': ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-native-decode=OFF', '--duckdb-cdc-batch-bytes=1024',
                   '--duckdb-cdc-batch-timeout-ms=1', '--loose-duckdb-allow-run-in-duckdb=ON']}
ONLINE_FLAGS = STAGED + ['--duckdb-cdc-checkpoint-wal-bytes=65536', '--duckdb-cdc-vacuum-swap=ON',
                         '--duckdb-cdc-vacuum-min-dead-percent=20', '--duckdb-cdc-vacuum-online=ON',
                         '--loose-duckdb-allow-run-in-duckdb=ON', '--max-allowed-packet=16777216']
ONLINE_DDL_KINDS = ('truncate', 'deleteall', 'alter', 'recreate')
ONLINE_DDL_PHASES = ('copy', 'catchup')
ONLINE_NAMES = (['onlinelate_delete', 'onlinelocal_delete', 'onlinelocal_truncate', 'onlinecapbytes', 'onlineshape_wide',
                 'onlineshape_textkey', 'onlineshape_empty', 'onlineshape_tiny', 'onlinechunk', 'onlinekill_chunk', 'onlinedata', 'onlinepick_rename', 'onlinepick_default', 'onlinefail_copy', 'onlinefail_swap',
                 'onlinefail_drop', 'onlineleftover', 'onlinecap', 'onlinefast', 'onlinerace', 'onlinerowid', 'onlineinterrupted'] +
                ['onlineddl_' + kind + '_' + phase for kind in ONLINE_DDL_KINDS for phase in ONLINE_DDL_PHASES])
EXTRA['memory'] = ['--duckdb-cdc-inject-workers=2', '--duckdb-cdc-apply-pipeline=ON',
                   '--duckdb-cdc-apply-accumulate=ON', '--duckdb-cdc-accumulate-bytes=65536',
                   '--duckdb-cdc-native-decode=ON', '--duckdb-cdc-batch-bytes=4096',
                   '--duckdb-cdc-batch-timeout-ms=1']
EXTRA['onlinebig'] = ONLINE_FLAGS + ['--duckdb-cdc-vacuum-every=1', '--duckdb-cdc-native-decode=ON',
                                        '--max-allowed-packet=67108864']
for keys_kind in ('int', 'text'):
    EXTRA['onlinekeys_' + keys_kind] = ONLINE_FLAGS + ['--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-native-decode=ON']
for online_name in ONLINE_NAMES:
    EXTRA[online_name] = ONLINE_FLAGS + ['--duckdb-cdc-vacuum-every=' + ('1' if online_name in
                                                                          ('onlinefast', 'onlinerace') else '2')]
base_start = c.start


APPLY_PINS = ['--duckdb-cdc-apply-pipeline=OFF', '--duckdb-cdc-apply-accumulate=OFF',
              '--duckdb-cdc-native-decode=OFF']


def staged_start(node, extra=None):
    if node == 'target' and extra is not None:
        named = {flag.split('=', 1)[0] for flag in EXTRA[SCENARIO]}
        extra = extra + [pin for pin in APPLY_PINS if pin.split('=', 1)[0] not in named] + EXTRA[SCENARIO]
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
    c.stop('target')
    c.check('target memory accounting at shutdown', 'Internal memory accounting error' not in c.log_text())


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
    definition = ('CREATE TABLE cdc_test.indexed_key(id VARCHAR(20) PRIMARY KEY, v INT NOT NULL) '
                  'DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci ENGINE=')
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + definition + 'InnoDB')
    c.sql('target', 'SET GLOBAL duckdb_ignore_pk=OFF; ' + definition + 'DuckDB; SET GLOBAL duckdb_ignore_pk=ON')
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.s(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.`p(x`(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    for low in range(1, 2001, 100):
        values = ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 100))
        c.sql('source', 'INSERT INTO cdc_test.s VALUES' + values + '; INSERT INTO cdc_test.`p(x` VALUES' + values)
    c.sql('source', 'USE cdc_test; INSERT INTO cdc_test.indexed_key SELECT seq, seq FROM seq_1_to_500')
    tables = ('t', 'u', 's', 'p(x', 'indexed_key')
    c.drain('static and churned tables created', tables)
    before = table_oids()
    c.check('catalog lists the new tables', 's' in before and 'p(x' in before)
    c.sql('source', 'DELETE FROM cdc_test.indexed_key WHERE v > 10')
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
    c.check('the separately indexed table was skipped', after['indexed_key'], before['indexed_key'])
    c.check('the unique index survived', 'mdb_pk_indexed_key' in ''.join(c.sql('target',
            "SELECT run_in_duckdb('SELECT index_name FROM duckdb_indexes() WHERE is_unique')")))


def compactspace():
    free = c.ROOT / 'free.bytes'
    free.write_text('1')
    os.environ['DUCKDB_CDC_TEST_FREE_BYTES'] = str(free)
    c.setup()
    c.enable()
    c.drain('initial drain')
    value = "(SELECT GROUP_CONCAT(SHA2(CONCAT(s.seq, '-', p.seq), 512) SEPARATOR '') FROM seq_1_to_%d AS p)"
    tables = {'few_large': 'id <= 1000', 'few_small': 'id > 50000'}
    for table in tables:
        c.sql('source', 'USE cdc_test; SET SESSION group_concat_max_len=1000000; CREATE TABLE ' + table +
              '(id INT PRIMARY KEY, v MEDIUMTEXT NOT NULL) ENGINE=InnoDB')
        c.sql('source', 'USE cdc_test; SET SESSION group_concat_max_len=1000000; '
              'INSERT INTO ' + table + ' SELECT s.seq, IF(s.seq <= 1000, ' + value % 160 +
              ", 'x') FROM seq_1_to_100000 AS s")
    digest = 'SELECT id, LENGTH(v), MD5(v) FROM cdc_test.'

    def drained(name):
        c.drain(name)
        for table in tables:
            c.check(name + ': ' + table + ' equals the source', c.sql('target', digest + table + ' ORDER BY id') ==
                    c.sql('source', digest + table + ' ORDER BY id'))

    def churn(checkpoints):
        start = int(c.status()['duckdb_cdc_background_checkpoints'])
        deadline = time.monotonic() + 90
        while int(c.status()['duckdb_cdc_background_checkpoints']) < start + checkpoints:
            if time.monotonic() > deadline:
                raise AssertionError('background checkpoints did not run: ' + repr(c.status()))
            c.sql('source', 'USE cdc_test; UPDATE u SET v=v+1; INSERT INTO cdc_test.t SELECT seq + ' +
                  str(int(time.monotonic() * 1000) % 1000000 * 1000) + ', seq FROM seq_1_to_900')
            time.sleep(0.2)

    drained('tables filled')
    churn(2)
    for table, live in tables.items():
        c.sql('source', 'DELETE FROM cdc_test.' + table + ' WHERE NOT (' + live + ')')
    drained('rows deleted')
    before = table_oids()
    free.write_text(str(16 << 20))
    churn(6)
    drained('after the attempts')
    after = table_oids()
    c.check('large rows left of a mostly deleted table do not fit and are not copied',
            after['few_large'], before['few_large'])
    c.check('small rows left of a mostly deleted table fit and are compacted',
            after['few_small'] != before['few_small'])
    c.check('the skipped table is reported once',
            c.log_text().count('table few_large is not compacted, its copy needs'), 1)
    free.write_text(str(1 << 40))
    deadline = time.monotonic() + 180
    while table_oids()['few_large'] == after['few_large'] and time.monotonic() < deadline:
        churn(1)
    drained('after space was freed')
    c.check('the skipped table is compacted once space is free', table_oids()['few_large'] != after['few_large'])
    c.check('no compaction failed', c.status()['duckdb_cdc_vacuum_checkpoint_failures'], '0')


def plans():
    c.setup()
    c.enable()
    c.drain('initial drain')
    for i in range(300):
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(' + str(5000 + i) + ',' + str(i) + '); FLUSH NO_WRITE_TO_BINLOG TABLES')
    c.drain('native decode across 300 table ids')
    values = c.status()
    c.check('native decode used', int(values['duckdb_cdc_native_batches']) > 0)


def mixed():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.a(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.b(id INT PRIMARY KEY,amount DECIMAL(10,2) NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.d(id INT PRIMARY KEY,at DATETIME NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.e(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    tables = ('t', 'u', 'a', 'b', 'd', 'e')
    c.drain('tables created', tables)
    before = c.status()
    for low in range(1, 301, 30):
        c.sql('source', 'INSERT INTO cdc_test.u VALUES' +
              ','.join('(' + str(10000 + i) + ',' + str(i) + ')' for i in range(low, low + 30)))
    c.drain('native only batches', tables)
    values = c.status()
    c.check('native batches without fallback', int(values['duckdb_cdc_native_batches']) >
            int(before['duckdb_cdc_native_batches']))
    held = int(values['duckdb_cdc_native_fallbacks'])
    for low in range(1, 301, 30):
        c.sql('source', 'INSERT INTO cdc_test.a VALUES' +
              ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 30)) + '; '
              'INSERT INTO cdc_test.b VALUES' +
              ','.join('(' + str(i) + ',' + str(i) + '.25)' for i in range(low, low + 30)) + '; '
              'INSERT INTO cdc_test.e VALUES' +
              ','.join('(' + str(i) + ',' + str(i) + ')' for i in range(low, low + 30)) + '; '
              'INSERT INTO cdc_test.d VALUES' +
              ','.join('(' + str(i) + ",'2026-01-01 00:00:00')" for i in range(low, low + 30)) + '; '
              'INSERT INTO cdc_test.u VALUES' +
              ','.join('(' + str(20000 + i) + ',' + str(i) + ')' for i in range(low, low + 30)))
    c.drain('unsupported types next to a native table', tables)
    c.sql('source', 'START TRANSACTION; UPDATE cdc_test.a JOIN cdc_test.b ON a.id=b.id SET a.v=a.v+1, b.amount=b.amount+1 '
          'WHERE a.id<=150; UPDATE cdc_test.a JOIN cdc_test.e ON a.id=e.id SET a.v=a.v+1, e.v=e.v+7 '
          'WHERE a.id>100 AND a.id<=200; COMMIT; UPDATE cdc_test.a SET v=v+1 WHERE id>250; UPDATE cdc_test.d SET at=\'2027-01-01 00:00:00\' '
          'WHERE id>100; DELETE FROM cdc_test.b WHERE id>200; UPDATE cdc_test.u SET v=v+1 WHERE id>=20000')
    c.drain('a statement spanning a supported and an unsupported table, updates and deletes', tables)
    values = c.status()
    c.check('fallback used for the unsupported tables', int(values['duckdb_cdc_native_fallbacks']) > held)


def nativekeys():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.k1(name VARCHAR(40) NOT NULL PRIMARY KEY, v INT NULL, note VARCHAR(300) NULL) '
          'ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin; '
          'CREATE TABLE cdc_test.k2(a INT NOT NULL, b VARCHAR(20) NOT NULL, v BIGINT UNSIGNED NULL, PRIMARY KEY(a, b)) '
          'ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin; '
          'CREATE TABLE cdc_test.k3(d DOUBLE NOT NULL PRIMARY KEY, v INT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.k4(name VARCHAR(20) NOT NULL PRIMARY KEY, v INT NULL) ENGINE=InnoDB '
          'DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci; '
          'CREATE TABLE cdc_test.k5(name VARCHAR(20) NOT NULL PRIMARY KEY, v INT NULL) ENGINE=InnoDB '
          'DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_spanish_ci')
    tables = ('t', 'u', 'k1', 'k2', 'k3', 'k4', 'k5')
    c.drain('tables created', tables)
    c.sql('source', "USE cdc_test; SET NAMES utf8mb4; INSERT INTO k5 VALUES ('n', 1), ('ñ', 2)")
    c.drain('keys that differ in MariaDB but are equal for a case and accent insensitive collation', tables)
    for round in range(3):
        c.disable()
        base = round * 100
        names = ["'key-%d'" % (base + i) for i in range(30)] + ["''" if round == 0 else "'empty-%d'" % round, "'ключ-%d'" % round, "'trailing %d '" % round]
        k1 = ','.join("(%s, %d, %s)" % (n, i, 'NULL' if i % 3 == 0 else "REPEAT('n', 290)") for i, n in enumerate(names))
        k2 = ','.join("(%d, 'b%d', %s)" % (i % 4, base + i, 'NULL' if i % 2 else str(i)) for i in range(40))
        k3 = ','.join("(%s, %d)" % (d, i) for i, d in
                      enumerate([base + 0.5, base - 1.25, base + 3e10, 0, -base - 7.75, 1e-9 * (round + 1)]))
        c.sql('source', 'USE cdc_test; SET NAMES utf8mb4; INSERT INTO k1 VALUES ' + k1 + '; '
              "UPDATE k1 SET name=CONCAT(name, '-moved') WHERE v % 4 = 1; DELETE FROM k1 WHERE v % 5 = 2; "
              "INSERT INTO k1 VALUES ('key-" + str(base + 5) + "', 7, NULL) ON DUPLICATE KEY UPDATE v=v+1; "
              'INSERT INTO k2 VALUES ' + k2 + '; '
              "UPDATE k2 SET b=CONCAT(b, 'x') WHERE a = 1; DELETE FROM k2 WHERE a = 2 AND v > 20; "
              'INSERT INTO k3 VALUES ' + k3 + '; UPDATE k3 SET d=d+1 WHERE v % 2 = 0; DELETE FROM k3 WHERE v = 1; '
              "INSERT INTO k4 VALUES ('abc" + str(round) + "', 1), ('def" + str(round) + "', 2), ('ghi" + str(round) + "', 3); "
              "UPDATE k4 SET name=UPPER(name) WHERE name LIKE 'abc%'; UPDATE k4 SET name=UPPER(name) WHERE name LIKE 'def%'; "
              "UPDATE k4 SET name=LOWER(name) WHERE name LIKE 'def%'; "
              "UPDATE k5 SET v=v+10 WHERE name='n'")
        c.enable()
        c.drain('text, composite and floating point keys, moves and deletes, round ' + str(round), tables)
        c.disable()
        c.sql('source', 'UPDATE cdc_test.k1 SET v=v+100 WHERE v % 2 = 0; DELETE FROM cdc_test.k2 WHERE a = 3; '
              'DELETE FROM cdc_test.k3 WHERE v = 3')
        c.enable()
        c.drain('keys of an earlier flush changed later, round ' + str(round), tables)
    values = c.status()
    c.check('native decode used', int(values['duckdb_cdc_native_batches']) > 0)
    c.check('no batch fell back to BINLOG', values['duckdb_cdc_native_fallbacks'], '0')
    c.disable()
    c.sql('source', "USE cdc_test; SET NAMES utf8mb4; UPDATE k5 SET v=3 WHERE name='n'")
    c.enable()
    c.drain('an update of one of two collation-equal keys keeps the other row', tables)


TEXT_KEY_TABLES = ('tn', 'tf', 'tc', 'tcf', 'fb')
TEXT_KEY_TABLE_SQL = (
    'CREATE TABLE cdc_test.tn(name VARCHAR(20) NOT NULL PRIMARY KEY, v INT NOT NULL) %(t)s; '
    'CREATE TABLE cdc_test.tf(name VARCHAR(20) NOT NULL PRIMARY KEY, v INT NOT NULL, d DECIMAL(10,2) NOT NULL) %(t)s; '
    'CREATE TABLE cdc_test.tc(name VARCHAR(20) NOT NULL, a INT NOT NULL, v INT NOT NULL, PRIMARY KEY(name, a)) %(t)s; '
    'CREATE TABLE cdc_test.tcf(name VARCHAR(20) NOT NULL, a INT NOT NULL, v INT NOT NULL, d DECIMAL(10,2) NOT NULL, '
    'PRIMARY KEY(name, a)) %(t)s; '
    'CREATE TABLE cdc_test.fb(id INT PRIMARY KEY, d DECIMAL(10,2) NOT NULL) ENGINE=InnoDB')


def text_key_row(table, name, v, a=1):
    values = {'tn': "'%s', %d", 'tf': "'%s', %d, 1.5", 'tc': "'%s', " + str(a) + ", %d",
              'tcf': "'%s', " + str(a) + ", %d, 1.5"}[table]
    return 'INSERT INTO cdc_test.%s VALUES(%s)' % (table, values % (name, v))


def text_key_statements(round):
    statements = []
    pads = [0]

    def pad():
        pads[0] += 1
        return 'INSERT INTO cdc_test.fb VALUES(%d, 1.5)' % (round * 1000 + pads[0])

    for table in ('tn', 'tf', 'tc', 'tcf'):
        key = 'name' if table in ('tn', 'tf') else 'name, a'
        statements.append('DELETE FROM cdc_test.%s' % table)
        statements.append(pad())
        for name, v in (('n', 1), ('ñ', 2), ('mono', 3), ('moño', 4)):
            statements.append(text_key_row(table, name, v + round))
        if table in ('tc', 'tcf'):
            statements.append(text_key_row(table, 'n', 5, 2))
        statements.append(pad())
        statements.append("UPDATE cdc_test.%s SET v=v+10 WHERE name='n'" % table)
        statements.append("UPDATE cdc_test.%s SET name='nu' WHERE name='ñ'" % table)
        statements.append(pad())
        statements.append("DELETE FROM cdc_test.%s WHERE name='n'" % table)
        statements.append(text_key_row(table, 'ñ', 9 + round))
        statements.append(pad())
        statements.append("UPDATE cdc_test.%s SET v=v+100 WHERE name='moño'" % table)
        statements.append("DELETE FROM cdc_test.%s WHERE name='mono'" % table)
    return statements


def textkeys():
    c.ORDER_BY.update({'tn': 'HEX(name)', 'tf': 'HEX(name)', 'tc': 'HEX(name), a',
                       'tcf': 'HEX(name), a', 'fb': 'id'})
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'SET NAMES utf8mb4; ' + TEXT_KEY_TABLE_SQL %
          {'t': 'ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_spanish_ci'})
    c.drain('tables created', TEXT_KEY_TABLES)
    c.disable()
    c.sql('source', 'SET NAMES utf8mb4; ' + '; '.join(
        text_key_row(table, name, v) for table in ('tn', 'tf', 'tc', 'tcf')
        for name, v in (('n', 1), ('ñ', 2))))
    c.enable()
    c.drain('two keys that MariaDB tells apart and a case and accent insensitive DuckDB collation does not',
            TEXT_KEY_TABLES)
    for table in ('tn', 'tf', 'tc', 'tcf'):
        c.check('both rows reached ' + table,
                c.sql('target', 'SELECT HEX(name) FROM cdc_test.' + table + ' ORDER BY HEX(name)'),
                ['6E', 'C3B1'])
    for round in range(3):
        c.disable()
        c.sql('source', 'SET NAMES utf8mb4; ' + '; '.join(text_key_statements(round)))
        c.enable()
        c.drain('text keys over native, BINLOG and mixed flushes, round ' + str(round), TEXT_KEY_TABLES)
    values = c.status()
    c.check('both paths were used', int(values['duckdb_cdc_native_batches']) > 0 and
            int(values['duckdb_cdc_native_fallbacks']) > 0, True)
    c.disable()
    c.sql('source', "SET NAMES utf8mb4; UPDATE cdc_test.tn SET v=v+1 WHERE name='ñ'; "
          "UPDATE cdc_test.tf SET v=v+1 WHERE name='ñ'; DELETE FROM cdc_test.tc WHERE name='ñ'; "
          "DELETE FROM cdc_test.tcf WHERE name='ñ'")
    c.enable()
    c.drain('one of two keys changed or deleted keeps the other row', TEXT_KEY_TABLES)


NAMED_KEY_TABLES = ('nn', 'nf', 'nc', 'nq')
NAMED_KEY_TABLE_SQL = (
    'CREATE TABLE cdc_test.nn(`Ñame` VARCHAR(20) NOT NULL PRIMARY KEY, v INT NOT NULL) %(t)s; '
    'CREATE TABLE cdc_test.nf(`Ñame` VARCHAR(20) NOT NULL PRIMARY KEY, v DECIMAL(10,2) NOT NULL) %(t)s; '
    'CREATE TABLE cdc_test.nc(v DECIMAL(10,2) NOT NULL, a INT NOT NULL, `Ñame` VARCHAR(20) NOT NULL, '
    'PRIMARY KEY(`Ñame`, a)) %(t)s; '
    'CREATE TABLE cdc_test.nq(`Ña "me", b` VARCHAR(20) NOT NULL PRIMARY KEY, v DECIMAL(10,2) NOT NULL) %(t)s')


def named_key_column(table):
    return '`Ña "me", b`' if table == 'nq' else '`Ñame`'


def named_key_insert(table, name, v):
    key = named_key_column(table)
    columns, values = key + ', v', "'%s', %d" % (name, v)
    if table == 'nc':
        columns, values = columns + ', a', values + ', 7'
    return 'INSERT INTO cdc_test.%s(%s) VALUES(%s)' % (table, columns, values)


def named_key_rows(node, table):
    key = named_key_column(table)
    return c.sql(node, 'SET NAMES utf8mb4; SELECT HEX(' + key + '), v FROM cdc_test.' + table +
                 ' ORDER BY HEX(' + key + ')')


def namedkeys():
    c.ORDER_BY.update({table: 'HEX(' + named_key_column(table) + ')' for table in NAMED_KEY_TABLES})
    c.setup()
    c.sql('source', 'SET NAMES utf8mb4; SET SESSION sql_log_bin=0; ' + NAMED_KEY_TABLE_SQL %
          {'t': 'ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_spanish_ci'})
    c.sql('target', 'SET NAMES utf8mb4; ' + NAMED_KEY_TABLE_SQL %
          {'t': 'ENGINE=DuckDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_spanish_ci'})
    c.enable()
    c.drain('initial drain', NAMED_KEY_TABLES)

    def replay(name, statements):
        c.disable()
        before = c.sql('target', 'SELECT sequence FROM _duckdb_cdc.checkpoints')
        c.sql('source', 'SET NAMES utf8mb4; ' + '; '.join(statements))
        c.enable()
        c.drain(name, NAMED_KEY_TABLES)
        for table in NAMED_KEY_TABLES:
            c.check(name + ': key bytes and values of ' + table, named_key_rows('target', table),
                    named_key_rows('source', table))
        c.check(name + ': the checkpoint moved', int(c.sql('target',
                'SELECT sequence FROM _duckdb_cdc.checkpoints')[0]) > int(before[0]))

    replay('two inserts', [named_key_insert(table, name, v) for table in NAMED_KEY_TABLES
                           for name, v in (('n', 1), ('ñ', 2))])
    for table in NAMED_KEY_TABLES:
        c.check('both keys reached ' + table, len(named_key_rows('target', table)), 2)
    replay('update of one key', ["UPDATE cdc_test.%s SET v=v+4 WHERE %s='n'" % (table, named_key_column(table))
                                 for table in NAMED_KEY_TABLES])
    replay('delete of one key', ["DELETE FROM cdc_test.%s WHERE %s='ñ'" % (table, named_key_column(table))
                                 for table in NAMED_KEY_TABLES])
    if SCENARIO == 'batchkeys':
        return
    before = c.status()
    statements = []
    for round in range(40):
        for table in NAMED_KEY_TABLES:
            key = named_key_column(table)
            statements += ["DELETE FROM cdc_test.%s WHERE %s='ñ'" % (table, key),
                           named_key_insert(table, 'ñ', round),
                           "UPDATE cdc_test.%s SET v=v+1 WHERE %s='n'" % (table, key)]
        statements.append('UPDATE cdc_test.nn JOIN cdc_test.nf ON nn.`Ñame`=nf.`Ñame` '
                          'SET nn.v=nn.v+1, nf.v=nf.v+1')
    replay('native, fallback and mixed flushes', statements)
    values = c.status()
    for name in ('native_fallbacks', 'merge_rows_targets', 'merge_table_targets', 'flushes'):
        c.check(name + ' grew', int(values['duckdb_cdc_' + name]) > int(before['duckdb_cdc_' + name]))


def onlinekeys(kind):
    paths = online_hooks(['copy', 'catchup'])
    tables = ('t', 'u', 'kk')
    c.ORDER_BY.update({'kk': 'b, a'})
    b_type = 'INT' if kind == 'int' else 'VARCHAR(12)'
    b_value = 'seq + 1000000' if kind == 'int' else "CONCAT('k', LPAD(seq, 8, '0'))"
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.kk(a INT NOT NULL, b ' + b_type + ' NOT NULL, v INT NOT NULL, '
          'PRIMARY KEY(b, a)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin')
    c.sql('source', 'USE cdc_test; INSERT INTO kk SELECT seq, ' + b_value + ', seq FROM seq_1_to_70000')
    c.drain('table filled', tables)

    def churn_to_pause(name):
        deadline = time.monotonic() + 240
        while time.monotonic() < deadline:
            if online_marker(paths[name]).exists():
                return
            c.sql('source', 'UPDATE cdc_test.kk SET v=v+1 WHERE a<=5000')
            time.sleep(0.3)
        raise AssertionError(name + ' pause not reached: ' + repr(c.status()))

    def native_change(low, high, step, dead):
        c.sql('source', 'USE cdc_test; UPDATE kk SET v=v+%d WHERE a BETWEEN %d AND %d; '
              'DELETE FROM kk WHERE a BETWEEN %d AND %d' % (step, low, high, dead, dead + 3))
        c.drain('keys of a native batch, a=%d..%d' % (low, high), tables)

    def binlog_change(low, high, step, dead):
        c.sql('target', 'SET GLOBAL duckdb_cdc_native_decode=OFF')
        c.sql('source', 'USE cdc_test; UPDATE kk SET v=v+%d WHERE a BETWEEN %d AND %d; '
              'DELETE FROM kk WHERE a BETWEEN %d AND %d' % (step, low, high, dead, dead + 3))
        c.drain('keys of a BINLOG batch, a=%d..%d' % (low, high), tables)
        c.sql('target', 'SET GLOBAL duckdb_cdc_native_decode=ON')

    churn_to_pause('copy')
    native_change(6000, 39999, 1000, 41000)
    binlog_change(40000, 70000, 2000, 6100)
    online_release(paths, 'copy')
    churn_to_pause('catchup')
    c.check('catch-up round pending', c.status()['duckdb_cdc_compaction_phase'], '5')
    binlog_change(6000, 6999, 4000, 7000)
    native_change(7100, 7999, 5000, 7050)
    binlog_change(8000, 8999, 6000, 9000)
    online_release(paths, 'catchup')
    values = online_wait(lambda v: int(v['duckdb_cdc_compactions']) >= 1 and online_idle(v), 'compaction finished')
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.check('a catch-up round ran', int(values['duckdb_cdc_compaction_rounds']) >= 1)
    c.check('native batches were applied', int(values['duckdb_cdc_native_batches']) > 0, True)
    c.drain('after the compaction, every row value equals the source', tables)
    c.check('no copy left behind', online_copy_tables(), [])


def fkstage():
    marker = c.ROOT / 'commit.fail'
    os.environ['DUCKDB_DT_TEST_COMMIT_FAIL'] = str(marker)
    c.ORDER_BY.update({'p': 'id', 'ch': 'id'})
    tables = ('t', 'u', 'p', 'ch')
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; '
          'CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.ch(id INT PRIMARY KEY, pid INT NOT NULL, d DECIMAL(10,2) NOT NULL) ENGINE=InnoDB')
    c.sql('target', 'CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v INT NOT NULL) ENGINE=DuckDB; '
          'CREATE TABLE cdc_test.ch(id INT PRIMARY KEY, pid INT NOT NULL, d DECIMAL(10,2) NOT NULL, '
          'FOREIGN KEY (pid) REFERENCES p(id)) ENGINE=DuckDB')
    c.enable()
    c.drain('initial drain', tables)
    before = c.status()
    marker.write_text('')
    c.sql('source', 'INSERT INTO cdc_test.p VALUES(1, 10), (2, 20); '
          'INSERT INTO cdc_test.ch VALUES(1, 1, 1.5), (2, 2, 2.5)')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('the checkpoint did not advance', values['duckdb_cdc_applied'], before['duckdb_cdc_applied'])
    c.check('no row of the foreign key tables was committed apart from the checkpoint',
            c.sql('target', 'SELECT (SELECT COUNT(*) FROM cdc_test.p), (SELECT COUNT(*) FROM cdc_test.ch)'), ['0\t0'])
    c.check('the refusal names the FOREIGN KEY', 'takes part in a FOREIGN KEY' in c.log_text(), True)
    c.stop('target')
    c.COMMANDS['target'] = ['--duckdb-cdc-apply-pipeline=OFF' if flag.startswith('--duckdb-cdc-apply-pipeline=') else flag
                            for flag in c.COMMANDS['target']]
    c.start('target')
    c.enable()
    c.drain('the same transactions applied with the pipeline off', tables)
    c.check('foreign key tables hold the source rows',
            c.sql('target', 'SELECT (SELECT COUNT(*) FROM cdc_test.p), (SELECT COUNT(*) FROM cdc_test.ch)'),
            ['2\t2'])


def fkupdate():
    tables = ('t', 'u', 'p', 'ch')
    c.ORDER_BY.update({'p': 'id', 'ch': 'id'})
    c.setup()
    seed = 'INSERT INTO cdc_test.p VALUES(1, 10), (2, 20); INSERT INTO cdc_test.ch VALUES(1, 1)'
    c.sql('source', 'SET SESSION sql_log_bin=0; '
          'CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.ch(id INT PRIMARY KEY, pid INT NOT NULL, '
          'FOREIGN KEY (pid) REFERENCES p(id)) ENGINE=InnoDB; ' + seed)
    c.sql('target', 'CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v INT NOT NULL) ENGINE=DuckDB; '
          'CREATE TABLE cdc_test.ch(id INT PRIMARY KEY, pid INT NOT NULL, '
          'FOREIGN KEY (pid) REFERENCES p(id)) ENGINE=DuckDB; ' + seed)
    c.enable()
    before = c.drain('initial drain', tables)
    rows = c.snapshot('target', tables)
    for table, change in (('p', 'UPDATE cdc_test.p SET v=11 WHERE id=1'),
                          ('ch', 'INSERT INTO cdc_test.ch VALUES(2, 2)')):
        c.sql('source', change)
        values = c.wait_state('ERROR', allow_error=True)
        c.check(table + ': the checkpoint did not advance', values['duckdb_cdc_applied'], before['duckdb_cdc_applied'])
        c.check(table + ': no row changed', c.snapshot('target', tables), rows)
        text = 'cdc_test.' + table + ' takes part in a FOREIGN KEY'
        c.check(table + ': the refusal names the FOREIGN KEY', text in c.log_text(), True)
        c.stop('target')
        c.COMMANDS['target'] += ['--duckdb-cdc-apply-pipeline=OFF', '--duckdb-cdc-inject-workers=1']
        c.start('target')
        c.enable()
        before = c.drain(table + ': the same change applied without the staged apply', tables)
        rows = c.snapshot('target', tables)
        c.stop('target')
        c.COMMANDS['target'] = c.COMMANDS['target'][:-2]
        c.start('target')
        c.enable()
        c.wait_state('RUNNING')
    c.check('the message names both settings', 'duckdb_cdc_apply_pipeline=OFF and duckdb_cdc_inject_workers=1'
            in c.log_text(), True)
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
    c.drain('tables outside the FOREIGN KEY still use the staged apply', tables)


def mergefail():
    c.setup()
    c.enable()
    c.drain('initial drain')
    before = c.status()
    c.sql('target', "SELECT run_in_duckdb('CREATE UNIQUE INDEX u_v_unique ON cdc_test.u(v)')")
    c.sql('source', 'INSERT INTO cdc_test.t VALUES (9001, 5); INSERT INTO cdc_test.u VALUES (9001, 7824319), (9002, 7824319)')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('the merge failed on the second table', 'merging staged rows failed: inserts: Constraint error' in c.log_text(), True)
    c.check('the duplicate value is absent from diagnostics',
            '7824319' not in c.log_text() + values['duckdb_cdc_error'])
    written = [line for line in c.log_text().splitlines() if 'inserting winners of cdc_test.' in line]
    c.check('the first table was written before the second one failed',
            [line.split('inserting winners of ')[1] for line in written], ['cdc_test.t', 'cdc_test.u'])
    c.check('the row written to the first table before the failure is not kept',
            '\n'.join(c.sql('target', 'SELECT COUNT(*), MAX(v) FROM cdc_test.t WHERE id=9001')), '0\tNULL')
    c.check('the rows of the failing table are not kept',
            '\n'.join(c.sql('target', 'SELECT COUNT(*), MAX(v) FROM cdc_test.u WHERE id>=9001')), '0\tNULL')
    c.check('the checkpoint did not advance', values['duckdb_cdc_applied'], before['duckdb_cdc_applied'])


def workerfail():
    c.setup()
    c.enable()
    c.drain('initial drain')
    before = c.status()
    c.sql('target', "SELECT run_in_duckdb('ALTER TABLE cdc_test.t DROP COLUMN v')")
    c.sql('source', 'INSERT INTO cdc_test.t VALUES (9101, 1), (9102, 2)')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('the checkpoint did not advance', values['duckdb_cdc_applied'], before['duckdb_cdc_applied'])
    c.check('the failure came from the injecting worker, not from the merge',
            'Too many appends for chunk' in c.log_text() and 'merging staged rows failed' not in c.log_text(), True)
    c.check('every submitted flush was collected before the error',
            int(values['duckdb_cdc_flushes_submitted']),
            int(values['duckdb_cdc_flushes']) + int(values['duckdb_cdc_flush_failures']))


def flip():
    os.environ['DUCKDB_CDC_TEST_MATERIALIZE_LOG'] = '1'
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.a(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.b(id INT PRIMARY KEY,amount DECIMAL(10,2) NOT NULL) ENGINE=InnoDB')
    tables = ('t', 'u', 'a', 'b')
    c.drain('tables created', tables)
    for round in range(4):
        c.disable()
        low = round * 50
        statements = []
        for i in range(25):
            key = low + i
            statements.append('INSERT INTO cdc_test.a VALUES(%d, %d)' % (key, i))
            statements.append('INSERT INTO cdc_test.b VALUES(%d, %d.5)' % (key, i))
            statements.append('UPDATE cdc_test.a SET v=v+1 WHERE id=%d' % key)
            if i % 5 == 0:
                statements.append('UPDATE cdc_test.a JOIN cdc_test.b ON a.id=b.id SET a.v=a.v+10, b.amount=b.amount+1 '
                                  'WHERE a.id=%d' % key)
            if i % 7 == 0:
                statements.append('DELETE FROM cdc_test.a WHERE id=%d' % key)
                statements.append('INSERT INTO cdc_test.a VALUES(%d, 99)' % key)
        c.sql('source', '; '.join(statements))
        c.enable()
        c.drain('a table that is native in some batches of a flush and BINLOG in others, round ' + str(round), tables)
    values = c.status()
    c.check('both paths were used', int(values['duckdb_cdc_native_batches']) > 0 and
            int(values['duckdb_cdc_native_fallbacks']) > 0, True)
    c.check('in-memory rows of a table were copied into a stage table to merge them with BINLOG rows',
            'in-memory rows of cdc_test.a materialised' in c.log_text(), True)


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


def flushes(first, count, compact_every=1024):
    c.disable()
    end = first + count
    start = first
    while start < end:
        stop = first + 1 if start == first else min(start + compact_every, end)
        c.sql('source', '; '.join("INSERT INTO cdc_test.w VALUES(" + str(i) + ", REPEAT('x', 1200))"
                                  for i in range(start, stop)))
        if start == first:
            c.enable()
        tables = ('t', 'u', 'w') if stop == end else ('t', 'u')
        c.drain('flush through row ' + str(stop - 1), tables, timeout=300)
        start = stop


def accumulate():
    c.setup()
    c.enable()
    c.drain('initial drain')
    for round in range(6):
        statements = []
        for i in range(300):
            key = 2000 + (i * 7 + round) % 40
            statements.append('INSERT INTO cdc_test.t VALUES(' + str(key) + ',' + str(i) +
                              ') ON DUPLICATE KEY UPDATE v=v+1')
            statements.append('REPLACE INTO cdc_test.u VALUES(' + str(key) + ',' + str(i) + ')')
            if i % 3 == 0:
                statements.append('DELETE FROM cdc_test.u WHERE id=' + str(key))
        c.sql('source', '; '.join(statements))
        c.drain('accumulated flushes while the reader is live, round ' + str(round))
    values = c.status()
    c.check('batches were accumulated into fewer flushes',
            int(values['duckdb_cdc_flushed_batches']) > int(values['duckdb_cdc_flushes']))


def bound():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, pad VARCHAR(1500) NOT NULL) ENGINE=InnoDB')
    c.drain('table created', ('t', 'u', 'w'))
    flushes(1, 1300)
    values = c.status()
    c.check('one flush per source transaction', int(values['duckdb_cdc_flushes']) >= 1300)
    idle = c.status()
    time.sleep(2)
    settled = c.status()
    c.check('flush count stands still while idle', settled['duckdb_cdc_flushes'], idle['duckdb_cdc_flushes'])
    c.check('flushed batch count stands still while idle',
            settled['duckdb_cdc_flushed_batches'], idle['duckdb_cdc_flushed_batches'])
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


ONLINE_PAUSES = {'copy': 'DUCKDB_CDC_TEST_ONLINE_COPY_PAUSE', 'catchup': 'DUCKDB_CDC_TEST_ONLINE_CATCHUP_PAUSE',
                 'swap': 'DUCKDB_CDC_TEST_ONLINE_SWAP_PAUSE', 'pick': 'DUCKDB_CDC_TEST_ONLINE_PICK_PAUSE',
                 'finish': 'DUCKDB_CDC_TEST_ONLINE_FINISH_PAUSE'}
ONLINE_FAILS = {'copy': 'DUCKDB_CDC_TEST_ONLINE_COPY_FAIL', 'swap': 'DUCKDB_CDC_TEST_ONLINE_SWAP_FAIL',
                'drop': 'DUCKDB_CDC_TEST_ONLINE_DROP_FAIL'}
ONLINE_TABLES = ('t', 'u', 'big')


def online_setup(rows=70000):
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.big(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    c.sql('source', 'USE cdc_test; INSERT INTO big SELECT seq, seq FROM seq_1_to_' + str(rows))
    c.drain('big table created', ONLINE_TABLES)


def online_churn_until(condition, label, limit=120):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if condition():
            return
        c.sql('source', 'UPDATE cdc_test.big SET v=v+1 WHERE id<=5000')
        time.sleep(0.3)
    raise AssertionError(label + ' not reached: ' + repr(c.status()))


def online_marker(path):
    return Path(str(path) + '.reached')


def online_leftover_copies():
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('SELECT ''copies='' || count(*) FROM duckdb_tables() "
                                     "WHERE table_name LIKE ''%__cdc_compact''')"))
    return int(re.search(r'copies=(\d+)', text).group(1))


def online():
    online_setup()
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 2, 'two online compactions')
    c.drain('after online compactions', ONLINE_TABLES)
    values = c.status()
    c.check('online compactions ran', int(values['duckdb_cdc_compactions']) >= 2)
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.check('no copy left behind', online_leftover_copies(), 0)
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())


def rss_mb():
    text = Path('/proc/' + str(c.SERVERS['target'].pid) + '/status').read_text()
    return int(re.search(r'VmRSS:\s+(\d+) kB', text).group(1)) // 1024


def memory():
    tables = 20
    c.setup()
    c.enable()
    c.drain('initial drain')
    for round in range(3):
        if round == 0:
            for t in range(1, tables + 1):
                c.sql('source', 'CREATE TABLE cdc_test.m' + str(t) +
                      '(id INT PRIMARY KEY, v INT NOT NULL, pad VARCHAR(100) NOT NULL) ENGINE=InnoDB')
            for t in range(1, tables + 1):
                c.sql('source', "INSERT INTO cdc_test.m" + str(t) + " VALUES " +
                      ','.join('(' + str(i) + ',' + str(i) + ",'x')" for i in range(1, 501)))
            c.drain('twenty tables created', tuple('m' + str(t) for t in range(1, tables + 1)))
        low = 1 + round * 100
        for t in range(1, tables + 1):
            c.sql('source', 'UPDATE cdc_test.m' + str(t) + ' SET v=v+1 WHERE id>=' + str(low) +
                  ' AND id<' + str(low + 200) + '; DELETE FROM cdc_test.m' + str(t) +
                  ' WHERE id>=' + str(low + 150) + ' AND id<' + str(low + 200))
        peak = [rss_mb()]
        deadline = time.monotonic() + 60
        started = int(c.status()['duckdb_cdc_received'])
        while time.monotonic() < deadline:
            peak.append(rss_mb())
            values = c.status()
            if int(values['duckdb_cdc_applied']) >= started and values.get('duckdb_cdc_buffered_records', '0') == '0':
                break
            time.sleep(0.1)
        c.drain('twenty tables changed, round ' + str(round), tuple('m' + str(t) for t in range(1, tables + 1)))
        peak.append(rss_mb())
        c.SUMMARY.setdefault('rss_peak_mb', []).append(max(peak))
    peaks = c.SUMMARY['rss_peak_mb']
    c.check('the peak memory does not grow from round to round', peaks[-1] <= peaks[0] + 64, True)
    c.check('the peak memory stays below 400 MB', peaks[-1] < 400, True)


def onlinebig():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.big(id INT PRIMARY KEY, v INT NOT NULL, pad VARCHAR(180) NOT NULL) '
          'ENGINE=InnoDB')
    for low in range(1, 5000001, 100000):
        c.sql('source', "USE cdc_test; INSERT INTO big SELECT seq + " + str(low - 1) + ", seq, REPEAT('x', 180) "
                        "FROM seq_1_to_100000")
    c.drain('five million rows created', ONLINE_TABLES)
    rows = c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big')
    c.check('the replicated table has every row', rows, ['5000000\t5000000'])
    reader = Session()
    try:
        reader.execute('BEGIN; SELECT COUNT(*) FROM cdc_test.big')
        started = time.monotonic()
        online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1,
                           'the first online compaction of a large table', limit=300)
        first = time.monotonic() - started
        c.check('the table was compacted while a reader held a snapshot', int(
            c.status().get('duckdb_cdc_compactions', '0')) >= 1)
        c.check('the reader still sees every row', reader.execute('SELECT COUNT(*) FROM cdc_test.big'), ['5000000'])
        reader.execute('COMMIT')
        started = time.monotonic()
        online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 2,
                           'the second online compaction of a large table', limit=300)
        second = time.monotonic() - started
    finally:
        reader.close()
    c.drain('after two online compactions of a large table', ONLINE_TABLES)
    values = c.status()
    c.check('online compactions ran twice', int(values['duckdb_cdc_compactions']) >= 2)
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.check('no copy left behind', online_leftover_copies(), 0)
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())
    c.check('the row count and the keys survived', c.sql(
        'target', 'SELECT COUNT(*), COUNT(DISTINCT id), SUM(v) FROM cdc_test.big'),
        c.sql('source', 'SELECT COUNT(*), COUNT(DISTINCT id), SUM(v) FROM cdc_test.big'))
    print('onlinebig: first compaction reached in %.1f s, second in %.1f s' % (first, second), flush=True)


def onlinekill(phase):
    paths = {}
    for name in ('copy', 'catchup') if phase == 'catchup' else (phase,):
        paths[name] = c.ROOT / (name + '.pause')
        paths[name].write_text('')
        os.environ[ONLINE_PAUSES[name]] = str(paths[name])
    online_setup()
    first = paths['copy'] if phase == 'catchup' else paths[phase]
    online_churn_until(lambda: online_marker(first).exists(), phase + ' pause')
    if phase == 'catchup':
        c.sql('source', 'UPDATE cdc_test.big SET v=v+1')
        c.drain('all keys changed while the copy is paused', ONLINE_TABLES)
        paths['copy'].unlink()
        online_churn_until(lambda: online_marker(paths['catchup']).exists(), 'catch-up round pause')
        c.check('compaction in the catch-up phase', c.status()['duckdb_cdc_compaction_phase'], '5')
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)
    c.check('target killed inside the ' + phase + ' phase', process.returncode, -signal.SIGKILL)
    for path in paths.values():
        if path.exists():
            path.unlink()
    c.start('target')
    c.check('big table intact after recovery',
            c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big'), ['70000\t70000'])
    c.enable()
    c.drain('CDC resumed after the kill', ONLINE_TABLES)
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1, 'compaction after recovery')
    c.drain('after the compaction that followed recovery', ONLINE_TABLES)
    c.check('no copy left behind', online_leftover_copies(), 0)
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())


def online_hooks(pauses=(), fails=()):
    paths = {}
    for name in pauses:
        paths[name] = c.ROOT / (name + '.pause')
        paths[name].write_text('')
        os.environ[ONLINE_PAUSES[name]] = str(paths[name])
    for name in fails:
        paths['fail_' + name] = c.ROOT / (name + '.fail')
        paths['fail_' + name].write_text('')
        os.environ[ONLINE_FAILS[name]] = str(paths['fail_' + name])
    return paths


def online_release(paths, *names):
    for name in names:
        if paths[name].exists():
            paths[name].unlink()


def online_wait(condition, label, limit=120):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        values = c.status()
        if condition(values):
            return values
        time.sleep(0.2)
    raise AssertionError(label + ' not reached: ' + repr(c.status()))


def online_idle(values):
    return values['duckdb_cdc_compaction_phase'] == '0'


def duck_rows(query):
    text = '\n'.join(c.sql('target', "SELECT run_in_duckdb('" + query.replace("'", "''") + "')"))
    return [row for row in text.replace('\\t', '\t').replace('\\n', '\n').split('\n') if row]


def duck_columns(table='big'):
    return duck_rows("SELECT column_name || '=' || coalesce(column_default, '') FROM duckdb_columns() "
                     "WHERE schema_name = 'cdc_test' AND table_name = '" + table + "' ORDER BY column_index")


def online_copy_tables():
    return [row for row in duck_rows("SELECT table_name FROM duckdb_tables() WHERE schema_name = 'cdc_test' "
                                     "AND table_name LIKE '%__cdc_compact' ORDER BY table_name")
            if row.endswith('__cdc_compact')]


def online_step_to_pause(paths, name):
    online_churn_until(lambda: online_marker(paths[name]).exists(), name + ' pause')


def online_data():
    paths = online_hooks(['copy', 'catchup'])
    online_setup()
    online_step_to_pause(paths, 'copy')
    c.sql('source', 'USE cdc_test; UPDATE big SET id=id+1000000 WHERE id BETWEEN 100 AND 400; '
          'DELETE FROM big WHERE id BETWEEN 1000 AND 1500; '
          'INSERT INTO big SELECT seq, seq+7 FROM seq_1000_to_1500; '
          'DELETE FROM big WHERE id BETWEEN 3000 AND 3100; UPDATE big SET v=v+1')
    c.drain('key change, delete then reinsert and a full update during the copy', ONLINE_TABLES)
    online_release(paths, 'copy')
    online_step_to_pause(paths, 'catchup')
    c.check('catch-up round pending', c.status()['duckdb_cdc_compaction_phase'], '5')
    c.sql('source', 'USE cdc_test; UPDATE big SET id=id-1000000 WHERE id BETWEEN 1000100 AND 1000200; '
          'UPDATE big SET id=id+2000000 WHERE id BETWEEN 1000300 AND 1000400; '
          'DELETE FROM big WHERE id BETWEEN 2000 AND 2100; '
          'INSERT INTO big SELECT seq, seq+11 FROM seq_2000_to_2100; '
          'DELETE FROM big WHERE id BETWEEN 5000 AND 5050')
    c.drain('keys changed again after the first replay', ONLINE_TABLES)
    online_release(paths, 'catchup')
    values = online_wait(lambda v: int(v['duckdb_cdc_compactions']) >= 1 and online_idle(v), 'compaction finished')
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.check('a catch-up round ran', int(values['duckdb_cdc_compaction_rounds']) >= 1)
    c.drain('after the compaction', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])
    c.check('big table distinct keys',
            c.sql('target', 'SELECT COUNT(*) = COUNT(DISTINCT id) FROM cdc_test.big'), ['1'])


def online_chunk():
    online_setup(400000)
    c.sql('source', 'DELETE FROM cdc_test.big WHERE id % 4 = 0')
    c.drain('a quarter of the rows deleted', ONLINE_TABLES)
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1, 'an online compaction')
    online_wait(online_idle, 'compaction ended')
    values = c.status()
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.drain('after the chunked copy', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])
    c.check('big table distinct keys',
            c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big'), ['300000\t300000'])


def online_chunk_kill():
    paths = online_hooks(['copy'])
    online_setup(400000)
    c.sql('source', 'DELETE FROM cdc_test.big WHERE id % 4 = 0')
    c.drain('a quarter of the rows deleted', ONLINE_TABLES)
    online_step_to_pause(paths, 'copy')
    committed = int(re.search(r'\d+', duck_rows('SELECT count(*) FROM cdc_test.big__cdc_compact')[-1]).group(0))
    c.check('whole row groups of the copy are committed during the copy', committed >= 122880)
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)
    online_release(paths, 'copy')
    c.start('target')
    c.check('big table intact after recovery',
            c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big'), ['300000\t300000'])
    c.enable()
    c.drain('CDC resumed after the kill', ONLINE_TABLES)
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1, 'compaction after recovery')
    online_wait(online_idle, 'compaction ended')
    c.drain('after the compaction that followed recovery', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])


DDL_STATEMENTS = {
    'truncate': 'USE cdc_test; TRUNCATE TABLE big; INSERT INTO big SELECT seq, seq FROM seq_1_to_100',
    'deleteall': 'USE cdc_test; DELETE FROM big; INSERT INTO big SELECT seq, seq FROM seq_1_to_100',
    'alter': 'USE cdc_test; ALTER TABLE big ADD COLUMN w INT NULL; INSERT INTO big VALUES(900001, 1, 2)',
    'recreate': 'USE cdc_test; DROP TABLE big; CREATE TABLE big(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
                'INSERT INTO big SELECT seq, seq FROM seq_1_to_100'}


def online_ddl(kind, phase):
    paths = online_hooks(['copy', 'catchup'])
    online_setup()
    online_step_to_pause(paths, 'copy')
    if phase == 'catchup':
        c.sql('source', 'UPDATE cdc_test.big SET v=v+1')
        c.drain('all keys changed while the copy is paused', ONLINE_TABLES)
        online_release(paths, 'copy')
        online_step_to_pause(paths, 'catchup')
    before = int(c.status()['duckdb_cdc_compaction_failures'])
    c.sql('source', DDL_STATEMENTS[kind])
    c.drain(kind + ' during the ' + phase + ' phase', ONLINE_TABLES)
    online_release(paths, 'copy', 'catchup')
    values = online_wait(online_idle, 'compaction ended')
    if kind != 'deleteall':
        c.check('the compaction was abandoned', int(values['duckdb_cdc_compaction_failures']) > before)
    c.drain('after the compaction ended', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())
    count = c.sql('source', 'SELECT COUNT(*) FROM cdc_test.big')
    c.check('row count of big equals the source', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.big'), count)


def online_pick(kind):
    paths = online_hooks(['pick'])
    online_setup()
    online_step_to_pause(paths, 'pick')
    c.drain('settled before the column change', ONLINE_TABLES)
    statement = {'rename': 'ALTER TABLE cdc_test.big CHANGE v w INT NOT NULL',
                 'default': 'ALTER TABLE cdc_test.big ALTER v SET DEFAULT 5'}[kind]
    c.sql('target', statement)
    expected = duck_columns()
    online_release(paths, 'pick')
    online_wait(lambda v: int(v['duckdb_cdc_compaction_failures']) >= 1 and online_idle(v),
                'compaction refused')
    c.check('column definition of the live table unchanged', duck_columns(), expected)
    c.check('row count of big unchanged', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.big'), ['70000'])
    c.check('no copy left behind', online_copy_tables(), [])


def online_fail(what):
    fails = ['copy', 'drop'] if what == 'drop' else [what]
    paths = online_hooks(fails=fails)
    online_setup()
    needed = 2 if what == 'drop' else 1
    online_churn_until(lambda: int(c.status()['duckdb_cdc_compaction_failures']) >= needed, 'a failed compaction', 180)
    if what == 'drop':
        c.check('the copy stays while it cannot be dropped', len(online_copy_tables()), 1)
    c.drain('table intact after the failure', ONLINE_TABLES)
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())
    for name in fails:
        paths['fail_' + name].unlink()
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1, 'compaction after the failure',
                       240)
    online_wait(online_idle, 'compaction ended')
    c.drain('after the compaction that followed the failure', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])


def online_leftover_user_table():
    paths = online_hooks(['copy'])
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.keep__cdc_compact(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB; '
          'INSERT INTO cdc_test.keep__cdc_compact VALUES(1,1),(2,2),(3,3)')
    c.sql('source', 'CREATE TABLE cdc_test.big(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
    c.sql('source', 'USE cdc_test; INSERT INTO big SELECT seq, seq FROM seq_1_to_70000')
    tables = ONLINE_TABLES + ('keep__cdc_compact',)
    c.drain('tables created', tables)
    online_step_to_pause(paths, 'copy')
    c.check('the compaction copy and the user table exist',
            sorted(online_copy_tables()), ['big__cdc_compact', 'keep__cdc_compact'])
    process = c.SERVERS.pop('target')
    process.kill()
    process.wait(timeout=10)
    online_release(paths, 'copy')
    c.start('target')
    c.check('user table kept after the startup cleanup', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.keep__cdc_compact'),
            ['3'])
    c.enable()
    c.drain('CDC resumed', tables)
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 1, 'compaction after recovery')
    online_wait(online_idle, 'compaction ended')
    c.check('only the user table remains', online_copy_tables(), ['keep__cdc_compact'])


def online_rowid():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'USE cdc_test; CREATE TABLE big(id INT PRIMARY KEY,v INT NOT NULL); INSERT INTO big SELECT seq,seq FROM seq_1_to_70000; '
          'CREATE TABLE hidden(id INT PRIMARY KEY,rowid INT,v INT); INSERT INTO hidden SELECT seq,seq%7,seq FROM seq_1_to_70000')
    tables = ONLINE_TABLES + ('hidden',)
    c.drain('tables created', tables)

    def skipped():
        c.sql('source', 'UPDATE cdc_test.hidden SET v=v+1 WHERE id<=20000')
        return ('table hidden is not compacted online' in (c.ROOT / 'target.err').read_text() and
                int(c.status()['duckdb_cdc_compactions']) >= 1)

    online_churn_until(skipped, 'a compaction next to a table with a column named rowid')
    c.drain('both tables', tables)
    online_wait(online_idle, 'compaction ended')
    c.check('no online compaction failed', c.status()['duckdb_cdc_compaction_failures'], '0')
    c.check('no copy left behind', online_copy_tables(), [])


def online_interrupted():
    online_setup()
    copy = ('CREATE TABLE cdc_test.big__cdc_compact(id INTEGER, v INTEGER); '
            "COMMENT ON TABLE cdc_test.big__cdc_compact IS 'DT online compaction copy'")
    c.check('a copy that nobody works on', online_leftover_copies() == 0 and 'rror' not in ' '.join(duck_rows(copy)))
    online_churn_until(lambda: int(c.status()['duckdb_cdc_compactions']) >= 1, 'a compaction in spite of the copy')
    c.drain('after the compaction', ONLINE_TABLES)
    online_wait(online_idle, 'compaction ended')
    c.check('no copy left behind', online_copy_tables(), [])


def online_cap():
    os.environ['DUCKDB_CDC_TEST_RETAIN_MAX_ROWS'] = '1000'
    paths = online_hooks(['copy'])
    online_setup()
    online_step_to_pause(paths, 'copy')
    before = int(c.status()['duckdb_cdc_compaction_failures'])
    c.sql('source', 'UPDATE cdc_test.big SET v=v+1 WHERE id<=5000')
    c.drain('more changed keys than the cap during the copy', ONLINE_TABLES)
    online_release(paths, 'copy')
    values = online_wait(online_idle, 'compaction ended')
    c.check('the compaction was abandoned', int(values['duckdb_cdc_compaction_failures']) > before)
    c.check('cap logged', 'more than 1000 changed keys' in (c.ROOT / 'target.err').read_text())
    c.drain('after the abandoned compaction', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])


def online_fast():
    online_setup()
    online_churn_until(lambda: int(c.status().get('duckdb_cdc_compactions', '0')) >= 4, 'four online compactions', 240)
    online_wait(online_idle, 'compaction ended')
    values = c.status()
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.drain('after the compactions', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])
    c.check('plain CHECKPOINT succeeds', plain_checkpoint())


def online_race():
    paths = online_hooks(['finish'])
    c.setup()
    c.enable()
    c.drain('initial drain')
    tables = ONLINE_TABLES + ('big2',)
    for name in ('big', 'big2'):
        c.sql('source', 'CREATE TABLE cdc_test.' + name + '(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB')
        c.sql('source', 'USE cdc_test; INSERT INTO ' + name + ' SELECT seq, seq FROM seq_1_to_70000')
    c.sql('target', 'CREATE TABLE cdc_test.pad(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=DuckDB')
    c.drain('both tables created', tables)
    deadline = time.monotonic() + 120
    while not online_marker(paths['finish']).exists():
        if time.monotonic() > deadline:
            raise AssertionError('swap pause not reached: ' + repr(c.status()))
        c.sql('source', 'UPDATE cdc_test.big SET v=v+1 WHERE id<=5000; UPDATE cdc_test.big2 SET v=v+1 WHERE id<=5000')
        time.sleep(0.3)
    start = int(c.status()['duckdb_cdc_background_checkpoints'])
    deadline = time.monotonic() + 15
    base = 0
    while time.monotonic() < deadline and int(c.status()['duckdb_cdc_background_checkpoints']) < start + 5:
        c.sql('target', 'USE cdc_test; INSERT INTO pad SELECT seq, seq FROM seq_' + str(base + 1) + '_to_' +
              str(base + 20000))
        base += 20000
        time.sleep(0.3)
    c.check('checkpoints finished while the swap started',
            int(c.status()['duckdb_cdc_background_checkpoints']) >= start + 3)
    online_release(paths, 'finish')
    online_wait(online_idle, 'compaction ended')
    values = c.status()
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    c.drain('after the swap', tables)
    c.check('no copy left behind', online_copy_tables(), [])
    c.check('big2 keeps its rows', c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big2'),
            ['70000\t70000'])
    c.check('big keeps its rows', c.sql('target', 'SELECT COUNT(*), COUNT(DISTINCT id) FROM cdc_test.big'),
            ['70000\t70000'])


CHURN_KEY = [100000]


def online_u_churn_until(condition, label, limit=240):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if condition(c.status()):
            return
        c.sql('source', 'USE cdc_test; INSERT INTO t SELECT seq + ' + str(CHURN_KEY[0]) + ', 1 FROM seq_1_to_3000')
        CHURN_KEY[0] += 3000
        time.sleep(0.3)
    raise AssertionError(label + ' not reached: ' + repr(c.status()))


def online_late_delete():
    paths = online_hooks(['pick', 'copy'])
    online_setup()
    online_step_to_pause(paths, 'pick')
    c.drain('settled before the manual delete', ONLINE_TABLES)
    session = Session()
    try:
        session.execute('BEGIN; DELETE FROM cdc_test.big')
        online_release(paths, 'pick')
        online_step_to_pause(paths, 'copy')
        before = int(c.status()['duckdb_cdc_compaction_failures'])
        session.execute('COMMIT')
    finally:
        session.close()
    online_release(paths, 'copy')
    values = online_u_churn_until(lambda v: online_idle(v) and int(v['duckdb_cdc_compaction_failures']) > before,
                                  'compaction refused')
    c.check('the deleted rows stay deleted', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.big'), ['0'])
    c.check('no copy left behind', online_copy_tables(), [])


def online_local(kind):
    paths = online_hooks(['copy'])
    online_setup()
    online_step_to_pause(paths, 'copy')
    c.drain('churn applied before the local change', ONLINE_TABLES)
    before = int(c.status()['duckdb_cdc_compaction_failures'])
    c.sql('target', 'DELETE FROM cdc_test.big' if kind == 'delete' else 'TRUNCATE TABLE cdc_test.big')
    c.check('the engine hook ran', 'DDL hook for cdc_test.big' in (c.ROOT / 'target.err').read_text())
    online_release(paths, 'copy')
    online_u_churn_until(lambda v: online_idle(v) and int(v['duckdb_cdc_compaction_failures']) > before,
                         'compaction refused')
    c.check('the table stays empty', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.big'), ['0'])
    c.check('no copy left behind', online_copy_tables(), [])


def online_cap_bytes():
    os.environ['DUCKDB_CDC_TEST_RETAIN_MAX_BYTES'] = '2000'
    paths = online_hooks(['copy'])
    online_setup()
    online_step_to_pause(paths, 'copy')
    before = int(c.status()['duckdb_cdc_compaction_failures'])
    c.sql('source', 'UPDATE cdc_test.big SET v=v+1 WHERE id<=5000')
    c.drain('keys above the byte cap changed during the copy', ONLINE_TABLES)
    online_release(paths, 'copy')
    values = online_wait(online_idle, 'compaction ended')
    c.check('the compaction was abandoned', int(values['duckdb_cdc_compaction_failures']) > before)
    c.check('byte cap logged', 'bytes of keys were kept' in (c.ROOT / 'target.err').read_text())
    c.drain('after the abandoned compaction', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])


SHAPES = {
    'wide': ('CREATE TABLE cdc_test.big(id INT PRIMARY KEY,v INT NOT NULL,w LONGTEXT) ENGINE=InnoDB',
             ['USE cdc_test; INSERT INTO big SELECT seq, seq, REPEAT(MD5(seq), 2000) FROM seq_' + str(low) +
              '_to_' + str(low + 19) for low in range(1, 3000, 20)],
             ['DELETE FROM cdc_test.big WHERE id % 3 = 0 AND id BETWEEN ' + str(low) + ' AND ' + str(low + 59)
              for low in range(1, 3000, 60)]),
    'textkey': ('CREATE TABLE cdc_test.big(id VARCHAR(40) PRIMARY KEY,v INT NOT NULL,w VARCHAR(30) NULL,n INT NULL) '
                'ENGINE=InnoDB',
                ["USE cdc_test; INSERT INTO big SELECT CONCAT('k', LPAD(seq, 9, '0')), seq, "
                 "IF(seq % 3 = 0, NULL, CONCAT('w', seq)), IF(seq % 5 = 0, NULL, seq) FROM seq_1_to_300000"],
                ['DELETE FROM cdc_test.big WHERE v % 4 = 0']),
    'empty': ('CREATE TABLE cdc_test.big(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB',
              ['USE cdc_test; INSERT INTO big SELECT seq, seq FROM seq_1_to_1000'],
              ['DELETE FROM cdc_test.big']),
    'tiny': ('CREATE TABLE cdc_test.big(id INT PRIMARY KEY,v INT NOT NULL) ENGINE=InnoDB',
             ['USE cdc_test; INSERT INTO big SELECT seq, seq FROM seq_1_to_50'],
             ['DELETE FROM cdc_test.big WHERE id % 5 < 2'])}


def online_shape(kind):
    ddl, inserts, deletes = SHAPES[kind]
    if kind == 'wide':
        os.environ['DUCKDB_CDC_TEST_COPY_COMMIT_BYTES'] = '16777216'
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', ddl)
    for statement in inserts:
        c.sql('source', statement)
    tables = ONLINE_TABLES if kind != 'wide' else ('t', 'u')
    c.drain('shape table filled', tables)
    start = int(c.status()['duckdb_cdc_background_checkpoints'])
    online_u_churn_until(lambda v: int(v['duckdb_cdc_background_checkpoints']) >= start + 2, 'checkpoints after the load')
    for statement in deletes:
        c.sql('source', statement)
    if kind == 'wide':
        c.check('wide rows left', c.sql('source', 'SELECT COUNT(*) FROM cdc_test.big'), ['2000'])
    c.drain('rows deleted', tables)
    online_u_churn_until(lambda v: int(v['duckdb_cdc_compactions']) >= 1 or int(v['duckdb_cdc_compaction_failures']) >= 1,
                         'a compaction attempt')
    values = online_wait(online_idle, 'compaction ended')
    c.check('the compaction finished', int(values['duckdb_cdc_compactions']) >= 1)
    c.check('no online compaction failed', values['duckdb_cdc_compaction_failures'], '0')
    if kind == 'wide':
        log = (c.ROOT / 'target.err').read_text()
        stats = re.findall(r'copy of big commits=(\d+) max_commit_bytes=(\d+)', log)
        c.check('the copy logged its commits', len(stats) >= 1)
        c.check('the copy was committed in several steps', int(stats[-1][0]) >= 6)
        c.check('no commit held more than the byte limit plus one row', int(stats[-1][1]) <= 16777216 + 131072)
        query = 'SELECT COUNT(*), SUM(LENGTH(w)), COUNT(DISTINCT MD5(w)), MIN(MD5(w)), MAX(MD5(w)) FROM cdc_test.big'
        c.check('wide table content equals the source', c.sql('target', query), c.sql('source', query))
    else:
        c.drain('after the compaction', ONLINE_TABLES)
    c.check('no copy left behind', online_copy_tables(), [])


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
    compact_every = 64
    os.environ['DUCKDB_CDC_TEST_COMPACT_WRITES'] = str(compact_every)
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'CREATE TABLE cdc_test.w(id INT PRIMARY KEY, pad VARCHAR(1500) NOT NULL) ENGINE=InnoDB')
    c.drain('table created', ('t', 'u', 'w'))
    flushes(1, 1300, compact_every)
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
        {'rows': rows, 'ddl': ddl, 'bypass': bypass, 'compact': compact, 'compactspace': compactspace, 'plans': plans, 'mixed': mixed, 'flip': flip, 'workerfail': workerfail, 'rowsnopipeline': rows, 'accumulatenative': accumulate, 'nativekeys': nativekeys, 'textkeys': textkeys, 'fkstage': fkstage, 'fknative': fkupdate, 'fkbinlog': fkupdate, 'namedkeys': namedkeys, 'batchkeys': namedkeys, 'onlinekeys_int': lambda: onlinekeys('int'), 'onlinekeys_text': lambda: onlinekeys('text'), 'mergefail': mergefail, 'clash': clash,
         'backoff': backoff, 'filtered': filtered, 'minimal': minimal, 'phase': phase,
         'leftover': leftover, 'snapshot': snapshot, 'snapshotdirect': snapshot,
         'bound': bound, 'accumulate': accumulate, 'memory': memory, 'onlinebig': onlinebig, 'race': race, 'compactkill': compactkill, 'holder': holder, 'holderreader': holderreader,
         'holderrace': holderrace, 'holderfail': holderfail,
         'selftest': selftest, 'selftestfail': selftestfail, 'window': window, 'logfail': logfail,
         'online': online, 'onlinebig': onlinebig, 'onlinekill_copy': lambda: onlinekill('copy'),
         'onlinekill_catchup': lambda: onlinekill('catchup'),
         'onlinekill_swap': lambda: onlinekill('swap'),
         'onlinelate_delete': online_late_delete, 'onlinelocal_delete': lambda: online_local('delete'),
         'onlinelocal_truncate': lambda: online_local('truncate'), 'onlinecapbytes': online_cap_bytes,
         'onlineshape_wide': lambda: online_shape('wide'), 'onlineshape_textkey': lambda: online_shape('textkey'),
         'onlineshape_empty': lambda: online_shape('empty'), 'onlineshape_tiny': lambda: online_shape('tiny'),
         'onlinechunk': online_chunk, 'onlinekill_chunk': online_chunk_kill, 'onlinedata': online_data, 'onlinepick_rename': lambda: online_pick('rename'),
         'onlinepick_default': lambda: online_pick('default'), 'onlinefail_copy': lambda: online_fail('copy'),
         'onlinefail_swap': lambda: online_fail('swap'), 'onlinefail_drop': lambda: online_fail('drop'),
         'onlineleftover': online_leftover_user_table, 'onlinecap': online_cap, 'onlinefast': online_fast,
         'onlinerace': online_race, 'onlinerowid': online_rowid, 'onlineinterrupted': online_interrupted,
         **{'onlineddl_' + kind + '_' + phase: (lambda k=kind, p=phase: online_ddl(k, p))
            for kind in ONLINE_DDL_KINDS for phase in ONLINE_DDL_PHASES}}[name]()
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
               for name in ('rows', 'ddl', 'bypass', 'compact', 'compactspace', 'plans', 'clash', 'backoff', 'filtered',
                            'minimal', 'phase', 'leftover', 'mixed', 'flip', 'workerfail', 'rowsnopipeline', 'accumulatenative', 'nativekeys', 'textkeys', 'namedkeys', 'batchkeys', 'fkstage', 'fknative', 'fkbinlog', 'mergefail', 'snapshot', 'snapshotdirect', 'bound', 'accumulate', 'race', 'compactkill', 'holder', 'holderreader', 'holderrace', 'holderfail', 'selftest', 'selftestfail', 'window', 'logfail', 'online',
                            'onlinekill_copy', 'onlinekill_catchup', 'onlinekill_swap', 'onlinekeys_int', 'onlinekeys_text') + tuple(ONLINE_NAMES)]
    sys.exit(1 if any(results) else 0)
