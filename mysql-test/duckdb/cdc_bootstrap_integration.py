import configparser
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import signal
import subprocess
import sys
import threading
import time
import traceback

import cdc_plugin_integration as c


DATABASE = 'cdc_bootstrap'
TABLES = {'sbtest1': ('id', 'k', 'c', 'pad'), 'sbtest2': ('id', 'k', 'c', 'pad'),
          'edge': ('id', 'nullable', 'bytes', 'amount', 'stamp')}
WORK = c.ROOT / 'bootstrap'
SPOOL = c.ROOT / 'spool'
SOURCE_CONFIG = c.ROOT / 'source-client.cnf'
TARGET_CONFIG = c.ROOT / 'target-client.cnf'
BOOTSTRAP = Path(__file__).resolve().parents[2] / 'cdc' / 'bootstrap.py'
PROCESSES = []


class Session:
    def __init__(self, node='source'):
        self.proc = subprocess.Popen(c.client(node), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, bufsize=1)
        PROCESSES.append(self.proc)
        self.lines = queue.Queue()
        self.count = 0
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.proc.stdout:
            self.lines.put(line.rstrip('\n'))
        self.lines.put(None)

    def execute(self, query):
        self.count += 1
        marker = 'bootstrap_transaction_' + str(self.count)
        self.proc.stdin.write(query + "; SELECT '" + marker + "';\n")
        self.proc.stdin.flush()
        output = []
        while True:
            line = self.lines.get(timeout=30)
            if line is None or line.startswith('ERROR '):
                raise RuntimeError('source transaction session: ' + repr(line))
            if line == marker:
                return output
            output.append(line)

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)
        c.check('held source session clean exit', self.proc.returncode, 0)


def private_config(path, values):
    parser = configparser.ConfigParser(interpolation=None)
    parser['client'] = values
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as output:
        parser.write(output)
    c.check(path.name + ' private permissions', path.stat().st_mode & 0o777, 0o600)


def helper(action, label=None):
    command = [sys.executable, '-B', str(BOOTSTRAP), action,
               '--source-config', str(SOURCE_CONFIG), '--target-config', str(TARGET_CONFIG),
               '--database', DATABASE, '--work-dir', str(WORK), '--tools-dir',
               os.environ['CDC_TEST_MYDUMPER_DIR'], '--tools-package', os.environ['CDC_TEST_MYDUMPER_PACKAGE'],
               '--ddl-frozen', '--threads', '2', '--rows', '1000']
    command += (['--min-free-gib', '1'] if action == 'dump' else
                ['--spool-directory', str(SPOOL)])
    c.SUMMARY['commands'].append(command)
    name = label or action
    with (c.ROOT / (name + '.log')).open('w') as output:
        result = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=300)
    if label is None:
        c.check(action + ' helper succeeds; see ' + name + '.log', result.returncode, 0)
    return result.returncode


def canonical_rows(node, table):
    fields = ["IFNULL(CONCAT('V',HEX(CAST(`" + column + "` AS BINARY))),'N')"
              for column in TABLES[table]]
    expression = "CONCAT(" + ",':',".join(fields) + ')'
    return c.sql(node, 'SET @cdc_bootstrap_verify=1; SELECT ' + expression + ' FROM ' + DATABASE +
                 '.`' + table + '` WHERE @cdc_bootstrap_verify=1 ORDER BY id')


def digest(rows):
    return {'rows': len(rows), 'sha256': hashlib.sha256(('\n'.join(rows) + '\n').encode()).hexdigest()}


def snapshot(node):
    return {table: canonical_rows(node, table) for table in TABLES}


def verify(name):
    source, target = snapshot('source'), snapshot('target')
    for table in TABLES:
        c.check(name + ' ' + table + ' exact canonical values', target[table] == source[table])
        c.check(name + ' ' + table + ' digest', digest(target[table]), digest(source[table]))
        c.check(name + ' ' + table + ' no duplicate primary keys',
                c.sql('target', 'SELECT COUNT(*)=COUNT(DISTINCT id) FROM ' + DATABASE + '.`' + table + '`'), ['1'])
    c.SUMMARY.setdefault('digests', {})[name] = {table: digest(rows) for table, rows in source.items()}


def checkpoint():
    rows = c.sql('target', 'SELECT sequence,file,position FROM _duckdb_cdc.checkpoints '
                 "WHERE stream='" + DATABASE + "-bootstrap'")
    c.check('one stream checkpoint', len(rows), 1)
    sequence, filename, position = rows[0].split('\t')
    return int(sequence), filename, int(position)


def drain(name):
    head = c.source_head()
    deadline = time.monotonic() + 120
    values = {}
    while time.monotonic() < deadline:
        values = c.status()
        if (values.get('duckdb_cdc_state') == 'RUNNING' and
                values.get('duckdb_cdc_received') == values.get('duckdb_cdc_applied') and
                values.get('duckdb_cdc_buffered_records', '0') == '0' and
                values.get('duckdb_cdc_pending_records', '0') == '0' and
                values.get('duckdb_cdc_metrics_ready') == '1' and
                values.get('duckdb_cdc_committer_phase', 'IDLE') == 'IDLE' and
                values.get('duckdb_cdc_applied_file') == head[0] and
                values.get('duckdb_cdc_applied_position') == head[1]):
            saved = checkpoint()
            c.check(name + ' durable checkpoint coordinates', list(saved[1:]), [head[0], int(head[1])])
            c.check(name + ' checkpoint sequence', saved[0], int(values['duckdb_cdc_applied']))
            verify(name)
            c.SUMMARY.setdefault('checkpoints', {})[name] = saved
            return values, saved
        time.sleep(0.1)
    raise TimeoutError(name + ': head=' + repr(head) + '; status=' + repr(values))


def replace_flags(values):
    names = {'--' + key for key in values}
    c.COMMANDS['target'] = [arg for arg in c.COMMANDS['target'] if arg.split('=', 1)[0] not in names]
    c.COMMANDS['target'] += ['--' + key + '=' + str(value) for key, value in values.items()]


def commits():
    return int(c.sql('source', "SHOW GLOBAL STATUS LIKE 'Com_commit'")[0].split('\t')[1])


def wait_workload(proc, floor):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        c.check('sysbench still running', proc.poll(), None)
        if commits() > floor + 2:
            return
        time.sleep(0.1)
    raise TimeoutError('sysbench did not commit transactions; see sysbench-run.log')


def stop_workload(proc):
    c.check('sysbench survived snapshot and load', proc.poll(), None)
    proc.send_signal(signal.SIGTERM)
    proc.wait(timeout=30)
    c.SUMMARY['sysbench_stop_code'] = proc.returncode
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if c.sql('source', "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE USER='bench'") == ['0']:
            return
        time.sleep(0.1)
    raise TimeoutError('sysbench connections have not closed')


def setup():
    if c.PLUGIN is None:
        raise RuntimeError('CDC_TEST_PLUGIN is required when no installed ha_duckdb.so is found')
    print('Artifacts: ' + str(c.ROOT), flush=True)
    c.check('CDC_TEST_MYDUMPER_DIR is configured', bool(os.environ.get('CDC_TEST_MYDUMPER_DIR')))
    c.ROOT.chmod(0o700)
    plugins = c.ROOT / 'plugins'
    plugins.mkdir()
    for name, path in (('ha_duckdb.so', c.PLUGIN), ('duckdb_cdc.so', c.CDC_PLUGIN)):
        (plugins / name).symlink_to(path.resolve())
        c.SUMMARY.setdefault('plugins', {})[name] = {'path': str(path), 'size': path.stat().st_size,
                                                   'mtime_ns': path.stat().st_mtime_ns}
    c.start('source', ['--log-bin=' + str(c.ROOT / 'source-bin'),
                      '--ssl-cert=' + str(c.TLS / 'server-cert.pem'),
                      '--ssl-key=' + str(c.TLS / 'server-key.pem'),
                      '--ssl-ca=' + str(c.TLS / 'cacert.pem')])
    c.sql('source', 'CREATE DATABASE ' + DATABASE)
    for host in ('localhost', '127.0.0.1'):
        c.sql('source', "CREATE USER 'backup'@'" + host + "' IDENTIFIED VIA mysql_native_password USING PASSWORD('" +
              c.PASSWORD + "') REQUIRE SSL; GRANT ALL PRIVILEGES ON *.* TO 'backup'@'" + host + "'")
    c.sql('source', "CREATE USER 'bench'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('" +
          c.PASSWORD + "'); GRANT ALL ON " + DATABASE + ".* TO 'bench'@'localhost'")
    c.start('target', ['--plugin-dir=' + str(plugins), '--plugin-maturity=gamma',
                      '--plugin-load-add=ha_duckdb.so', '--plugin-load-add=DUCKDB_CDC=duckdb_cdc.so',
                      '--duckdb-memory-limit=536870912', '--duckdb-dml-in-batch=ON', '--duckdb-ignore-pk=ON',
                      '--duckdb-cdc-enabled=OFF', '--duckdb-cdc-source-user=backup',
                      '--duckdb-cdc-source-password=' + c.PASSWORD,
                      '--duckdb-cdc-source-tls-ca=' + str(c.TLS / 'cacert.pem'),
                      '--duckdb-cdc-server-id=' + str(c.PORT_BASE + 2),
                      '--duckdb-cdc-batch-bytes=65536', '--duckdb-cdc-batch-timeout-ms=100'])
    for node in ('source', 'target'):
        c.SUMMARY.setdefault('versions', {})[node] = c.sql(node, 'SELECT VERSION()')[0]
    c.check('target starts disabled', c.sql('target', 'SELECT @@global.duckdb_cdc_enabled'), ['0'])
    private_config(SOURCE_CONFIG, {'host': 'localhost', 'port': str(c.PORT_BASE), 'user': 'backup',
                                  'password': c.PASSWORD, 'ssl-ca': str(c.TLS / 'cacert.pem')})
    private_config(TARGET_CONFIG, {'socket': str(c.ROOT / 'target.sock'), 'user': 'root', 'password': ''})
    command = ['sysbench', '/usr/share/sysbench/oltp_read_write.lua', '--db-driver=mysql',
               '--mysql-socket=' + str(c.ROOT / 'source.sock'), '--mysql-host=localhost',
               '--mysql-user=bench', '--mysql-password=' + c.PASSWORD, '--mysql-db=' + DATABASE,
               '--mysql-storage-engine=innodb', '--tables=2', '--table-size=2000', '--auto-inc=off',
               '--create-secondary=on', '--threads=2', '--rate=100', '--report-interval=1',
               '--rand-seed=42299', '--mysql-ignore-errors=1213,1020,1205']
    c.SUMMARY['commands'].append(command + ['prepare'])
    with (c.ROOT / 'sysbench-prepare.log').open('w') as output:
        result = subprocess.run(command + ['prepare'], stdout=output, stderr=subprocess.STDOUT, timeout=120)
    c.check('sysbench fixture prepared', result.returncode, 0)
    for table in ('sbtest1', 'sbtest2'):
        c.check(table + ' fixture rows', c.sql('source', 'SELECT COUNT(*) FROM ' + DATABASE + '.' + table), ['2000'])
    c.sql('source', 'CREATE TABLE ' + DATABASE + '.edge(id INT NOT NULL PRIMARY KEY, nullable VARCHAR(80) NULL, '
          'bytes VARBINARY(32) NULL, amount DECIMAL(18,4) NULL, stamp DATETIME NULL) ENGINE=InnoDB '
          "COMMENT='literal ENGINE=InnoDB; quote '' and ENGINE=InnoDB are data'; "
          'INSERT INTO ' + DATABASE + ".edge VALUES(1,NULL,X'0009275CFF',123456789.1200,'2024-02-29 12:34:56'),"
          "(2,'semicolon; quote '' slash \\\\',X'',-0.0100,NULL),(3,'',NULL,NULL,'2000-01-01 00:00:00')")
    c.check('all fixture tables InnoDB', c.sql('source', 'SELECT COUNT(*) FROM information_schema.TABLES '
            "WHERE TABLE_SCHEMA='" + DATABASE + "' AND ENGINE='InnoDB'"), ['3'])
    return command


def main():
    command = setup()
    initial_edge = canonical_rows('source', 'edge')
    held = Session()
    held.execute('START TRANSACTION; UPDATE ' + DATABASE + '.edge SET amount=amount+10 WHERE id=1; '
                 'INSERT INTO ' + DATABASE + ".edge VALUES(90,'held before dump',X'00FF',90.0000,'2025-01-01 01:02:03')")
    c.check('held transaction invisible before dump', canonical_rows('source', 'edge'), initial_edge)
    output = (c.ROOT / 'sysbench-run.log').open('w')
    c.HANDLES.append(output)
    c.SUMMARY['commands'].append(command + ['--time=600', 'run'])
    workload = subprocess.Popen(command + ['--time=600', 'run'], stdout=output, stderr=subprocess.STDOUT)
    PROCESSES.append(workload)
    wait_workload(workload, commits())
    before_dump = commits()
    helper('dump')
    c.check('sysbench commits during snapshot', commits() > before_dump)
    c.check('sysbench alive after dump', workload.poll(), None)
    manifest = json.loads((WORK / 'manifest.json').read_text())
    c.check('dump manifest state', manifest['state'], 'dumped')
    c.check('dump selects all fixture tables', sorted(manifest['tables']), sorted(TABLES))
    p0 = manifest['p0']
    c.SUMMARY['initial_coordinates'] = {'file': p0['file'], 'position': int(p0['position'])}
    held.execute('COMMIT')
    held.close()
    c.sql('source', 'FLUSH BINARY LOGS; INSERT INTO ' + DATABASE +
          ".edge VALUES(91,'after rotation',X'3B272200',-91.1200,'2025-03-04 05:06:07')")
    rotated = c.sql('source', 'SHOW MASTER STATUS')[0].split('\t')[0]
    c.check('actual source binlog rotation after dump', rotated != p0['file'])
    payload = next(path for path in (WORK / 'dump').glob('*.sql') if re.search(r'\.\d+\.sql$', path.name))
    original_payload = payload.read_bytes()
    original_manifest = (WORK / 'manifest.json').read_bytes()
    try:
        payload.write_bytes(original_payload + b'\n')
        c.check('load refuses changed data chunk', helper('load', 'tampered-data-refused') != 0)
        c.check('integrity refusal leaves manifest unchanged', (WORK / 'manifest.json').read_bytes() == original_manifest)
        c.check('integrity refusal creates no target tables', c.sql('target',
                "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='" + DATABASE + "'"), ['0'])
    finally:
        payload.write_bytes(original_payload)
    before_load = commits()
    helper('load')
    c.check('sysbench commits during load', commits() > before_load)
    stop_workload(workload)
    c.check('load manifest state', json.loads((WORK / 'manifest.json').read_text())['state'], 'loaded')
    c.check('P0 excludes held and post-rotation transactions', canonical_rows('target', 'edge'), initial_edge)
    c.check('all loaded tables DuckDB', c.sql('target', 'SELECT COUNT(*) FROM information_schema.TABLES '
            "WHERE TABLE_SCHEMA='" + DATABASE + "' AND UPPER(ENGINE)='DUCKDB'"), ['3'])
    for table in TABLES:
        columns = ('SELECT COLUMN_NAME,COLUMN_TYPE,IS_NULLABLE FROM information_schema.COLUMNS '
                   "WHERE TABLE_SCHEMA='" + DATABASE + "' AND TABLE_NAME='" + table + "' ORDER BY ORDINAL_POSITION")
        primary = ('SELECT COLUMN_NAME,ORDINAL_POSITION FROM information_schema.KEY_COLUMN_USAGE '
                   "WHERE TABLE_SCHEMA='" + DATABASE + "' AND TABLE_NAME='" + table +
                   "' AND CONSTRAINT_NAME='PRIMARY' ORDER BY ORDINAL_POSITION")
        c.check(table + ' column definitions preserved', c.sql('target', columns), c.sql('source', columns))
        c.check(table + ' primary key preserved', c.sql('target', primary), c.sql('source', primary))
    for table in ('sbtest1', 'sbtest2'):
        c.check(table + ' P0 snapshot rows', c.sql('target', 'SELECT COUNT(*) FROM ' + DATABASE + '.' + table), ['2000'])
    c.check('adversarial table comment preserved', c.sql('target', 'SELECT HEX(TABLE_COMMENT) FROM '
            "information_schema.TABLES WHERE TABLE_SCHEMA='" + DATABASE + "' AND TABLE_NAME='edge'"),
            c.sql('source', 'SELECT HEX(TABLE_COMMENT) FROM information_schema.TABLES '
                  "WHERE TABLE_SCHEMA='" + DATABASE + "' AND TABLE_NAME='edge'"))
    before = snapshot('target')
    manifest_before = (WORK / 'manifest.json').read_bytes()
    c.check('load refuses rerun', helper('load', 'load-refused') != 0)
    c.check('refused load leaves data unchanged', snapshot('target') == before)
    c.check('refused load leaves manifest unchanged', (WORK / 'manifest.json').read_bytes() == manifest_before)
    parser = configparser.ConfigParser(interpolation=None)
    parser.read(WORK / 'cdc-bootstrap.cnf')
    values = {key.replace('_', '-'): value.strip('"') for key, value in parser['mariadbd'].items()}
    expected = {'duckdb-cdc-source-host': 'localhost', 'duckdb-cdc-source-port': str(c.PORT_BASE),
                'duckdb-cdc-source-file': p0['file'], 'duckdb-cdc-source-position': str(p0['position']),
                'duckdb-cdc-include-tables': DATABASE + '.*', 'duckdb-cdc-stream': DATABASE + '-bootstrap',
                'duckdb-cdc-spool-directory': str(SPOOL), 'duckdb-cdc-enabled': 'OFF',
                'duckdb-cdc-inject-workers': '1', 'duckdb-cdc-apply-pipeline': 'OFF',
                'duckdb-cdc-apply-accumulate': 'OFF', 'duckdb-cdc-apply-hold': 'OFF',
                'duckdb-cdc-native-decode': 'OFF', 'duckdb-cdc-checkpoint-wal-bytes': '0',
                'duckdb-cdc-vacuum-swap': 'OFF', 'duckdb-cdc-reader-max-tps': '0'}
    for key, value in expected.items():
        c.check('generated ' + key, values.get(key), value)
    c.check('generated configuration has no credentials or plugin loads',
            not any('password' in key or 'user' in key or key.startswith('plugin-load') for key in values))
    c.stop('target')
    c.COMMANDS['target'][1] = '--defaults-file=' + str(WORK / 'cdc-bootstrap.cnf')
    c.start('target')
    c.check('generated P0 configuration keeps CDC disabled', c.sql('target', 'SELECT @@global.duckdb_cdc_enabled'), ['0'])
    c.check('server reads P0 from generated configuration', c.sql('target',
            'SELECT @@global.duckdb_cdc_source_file,@@global.duckdb_cdc_source_position'),
            [p0['file'] + '\t' + str(p0['position'])])
    c.enable()
    _, first = drain('P1 baseline catch-up across snapshot and rotation')
    c.disable()
    c.stop('target')
    replace_flags({'duckdb-cdc-inject-workers': '2', 'duckdb-cdc-apply-pipeline': 'ON',
                   'duckdb-cdc-apply-accumulate': 'ON', 'duckdb-cdc-native-decode': 'ON'})
    c.start('target')
    c.check('checkpoint survives pipeline restart', checkpoint(), first)
    c.check('pipeline mode flags', c.sql('target', 'SELECT @@global.duckdb_cdc_inject_workers,'
            '@@global.duckdb_cdc_apply_pipeline,@@global.duckdb_cdc_apply_accumulate,'
            '@@global.duckdb_cdc_native_decode'), ['2\t1\t1\t1'])
    work = []
    for number in range(30):
        work.append('START TRANSACTION; UPDATE ' + DATABASE + '.sbtest1 SET k=k+1 WHERE id=' + str(number + 1) +
                    '; UPDATE ' + DATABASE + '.sbtest2 SET k=k+2 WHERE id=' + str(number + 1) + '; COMMIT')
    c.sql('source', ';'.join(work))
    c.enable()
    values, native_checkpoint = drain('P2 native sysbench schema backlog')
    c.check('native decode actually used', int(values['duckdb_cdc_native_batches']) > 0)
    c.sql('source', 'START TRANSACTION; UPDATE ' + DATABASE + ".edge SET nullable='pipeline; quote ''',"
          "bytes=X'00015CFF',amount=-1234567.8900,stamp='2026-01-02 03:04:05' WHERE id=1; "
          'DELETE FROM ' + DATABASE + '.edge WHERE id=2; INSERT INTO ' + DATABASE +
          ".edge VALUES(92,NULL,X'00',NULL,NULL); COMMIT")
    _, second = drain('P2 pipeline edge values with native or supported fallback')
    c.check('checkpoint sequence advanced after restart', native_checkpoint[0] > first[0])
    c.check('edge transaction checkpoint advanced', second[0] > native_checkpoint[0])
    c.check('unsupported native types use supported fallback', int(c.status()['duckdb_cdc_native_fallbacks']) > 0)
    holder = Session('target')
    holder.execute('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    c.sql('source', ';'.join(work))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        blocked = c.status()
        if (blocked.get('duckdb_cdc_committer_phase') == 'FLUSHING' and
                int(blocked.get('duckdb_cdc_received', '0')) > int(blocked.get('duckdb_cdc_applied', '0'))):
            break
        time.sleep(0.05)
    else:
        raise TimeoutError('pipeline did not reach checkpoint-blocked flush: ' + repr(blocked))
    c.SUMMARY['blocked_before_crash'] = blocked
    c.SERVERS['target'].kill()
    c.SERVERS['target'].wait(timeout=15)
    c.check('owned target killed during catch-up', c.SERVERS['target'].returncode, -signal.SIGKILL)
    holder.proc.stdin.close()
    holder.proc.wait(timeout=10)
    c.start('target')
    c.enable()
    _, recovered = drain('P3 crash catch-up from durable checkpoint')
    c.check('crash replay progresses without duplicate transactions', recovered[0] > second[0])
    c.disable()
    c.stop('target')
    c.start('target')
    c.check('pipeline checkpoint persists', checkpoint(), recovered)
    verify('P3 data persists without replay')
    c.enable()
    _, unchanged = drain('P3 idle restart no duplicate replay')
    c.check('idle restart preserves checkpoint sequence', unchanged, recovered)
    c.disable()
    c.SUMMARY['status'] = 'pass'


if __name__ == '__main__':
    code = 0
    try:
        main()
    except BaseException:
        code = 1
        c.SUMMARY['status'] = 'fail'
        c.SUMMARY['error'] = traceback.format_exc()
        print(c.SUMMARY['error'], flush=True)
    finally:
        for process in reversed(PROCESSES):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        for node in reversed(list(c.SERVERS)):
            try:
                c.stop(node)
            except BaseException:
                code = 1
                c.SUMMARY['status'] = 'fail'
                c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
        for handle in c.HANDLES:
            handle.close()
        (c.ROOT / 'summary.json').write_text(json.dumps(c.SUMMARY, indent=2) + '\n')
        print(json.dumps({'status': c.SUMMARY['status'], 'checks': len(c.SUMMARY['checks']),
                          'artifacts': str(c.ROOT)}), flush=True)
    raise SystemExit(code)
