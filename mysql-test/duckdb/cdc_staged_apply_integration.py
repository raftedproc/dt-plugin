import json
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


def run(name):
    global SCENARIO
    SCENARIO = name
    try:
        {'rows': rows, 'ddl': ddl, 'bypass': bypass, 'compact': compact, 'plans': plans, 'clash': clash,
         'backoff': backoff, 'filtered': filtered, 'minimal': minimal, 'phase': phase,
         'leftover': leftover, 'bound': bound}[name]()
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
                            'minimal', 'phase', 'leftover', 'bound')]
    sys.exit(1 if any(results) else 0)
