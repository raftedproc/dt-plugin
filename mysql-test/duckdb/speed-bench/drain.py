#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import statistics as st
import threading
import signal
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[3]
TLS = Path('/usr/share/mariadb/mariadb-test/std_data')
PASSWORD = 'cdc_drain_bench_42'
SOURCE_PORT, TARGET_PORT, READER_ID = 25591, 25592, 25593
SERVER = '/usr/sbin/mariadbd'

p = argparse.ArgumentParser()
p.add_argument('command', choices=['prepare', 'drain', 'live', 'threads'])
p.add_argument('--root', type=Path, default=REPO / '.cache' / 'perf')
p.add_argument('--rows', type=int, default=1000000)
p.add_argument('--tables', type=int, default=8)
p.add_argument('--backlog-seconds', type=int, default=90)
p.add_argument('--load-threads', type=int, default=32)
p.add_argument('--variants', default='base,new')
p.add_argument('--runs', type=int, default=3)
p.add_argument('--rate', type=int, default=20000)
p.add_argument('--seconds', type=int, default=60)
p.add_argument('--duckdb-threads', type=int, default=0)
p.add_argument('--inject-workers', type=int, default=1)
p.add_argument('--pipeline', default='ON')
p.add_argument('--accumulate', default='ON')
p.add_argument('--native-decode', default='ON')
p.add_argument('--batch-bytes', type=int, default=33554432)
p.add_argument('--batch-timeout-ms', type=int, default=200)
p.add_argument('--checkpoint-wal-bytes', type=int, default=268435456)
p.add_argument('--vacuum-every', type=int, default=4)
p.add_argument('--vacuum-swap', default='ON')
p.add_argument('--extra', action='append', default=[])
p.add_argument('--sysbench-extra', action='append', default=[])
p.add_argument('--target-sql', action='append', default=[])
p.add_argument('--poll-ms', type=float, default=10.0)
p.add_argument('--delete-inserts', type=int, choices=[0, 1], default=1)
p.add_argument('--workload', choices=['write', 'insert'], default='write')
p.add_argument('--series', default='')
p.add_argument('--resume', action='store_true')
p.add_argument('--decimal-table', action='store_true')
p.add_argument('--text-rows', type=int, default=0)
p.add_argument('--text-rate', type=int, default=400)
p.add_argument('--cpus', default='')
p.add_argument('--burn', type=int, default=0)
p.add_argument('--threads-list', default='0')
p.add_argument('--aggregations', type=int, default=2)
p.add_argument('--big-rows', type=int, default=10000000)
p.add_argument('--load', action='store_true')
a = p.parse_args()

ROOT = a.root.resolve()
FIX = ROOT / 'fixture'
WORK = ROOT / 'work'
PLUGINS = {'new': (Path(os.environ.get('CDC_TEST_PLUGIN', REPO.parent / 'duckdb-engine' / 'build' / 'ha_duckdb.so')),
                   Path(os.environ.get('CDC_TEST_CDC_PLUGIN', REPO / 'build' / 'duckdb_cdc.so')))}
SERVERS = {}

GAUGES = {'duckdb_cdc_' + name for name in (
    'state', 'error', 'received_file', 'applied_file', 'apply_stage', 'received_position', 'applied_position',
    'pending_records', 'pending_bytes', 'oldest_pending_timestamp', 'received_commit_timestamp',
    'applied_commit_timestamp', 'source_connected', 'metrics_ready', 'status_epoch', 'backlog_records',
    'batch_records', 'batch_bytes', 'first_flush_offset_us', 'last_flush_offset_us', 'flush_stage_rows',
    'flush_keys', 'pending_age_seconds', 'apply_lag_seconds', 'spool_bytes', 'spool_index_bytes',
    'spool_records', 'buffered_records', 'buffered_bytes', 'committer_phase', 'committer_target')}
GAUGE_PREFIXES = ('duckdb_cdc_last_', 'duckdb_cdc_max_')


def log(*args):
    print(time.strftime('%H:%M:%S'), *args, flush=True)


def run(cmd, check=True, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if check and r.returncode:
        raise RuntimeError(' '.join(map(str, cmd)) + '\n' + r.stdout[-2000:] + r.stderr[-2000:])
    return r


def client(base, node):
    return ['mariadb', '--no-defaults', '--protocol=SOCKET', '--socket=' + str(base / (node + '.sock')), '-uroot',
            '--batch', '--raw', '--skip-column-names', '--skip-reconnect']


def sql(base, node, query):
    return run(client(base, node) + ['-e', query]).stdout.rstrip('\n')


def status(base):
    rows = sql(base, 'target', "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'").splitlines()
    return {k.lower(): v for k, v in (line.split('\t', 1) for line in rows)}


def settings(base):
    rows = sql(base, 'target', 'SHOW GLOBAL VARIABLES').splitlines()
    return {k: v for k, v in (line.split('\t', 1) for line in rows) if k.startswith('duckdb')}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def variant_modules(variant):
    name, *spec = variant.split('|')
    engine, dt = (spec + ['', ''])[:2]
    if '@' in name and not spec:
        name, _, engine = name.partition('@')
    if engine:
        return Path(engine), Path(dt) if dt else PLUGINS['new'][1]
    return PLUGINS['new']


def fingerprint(variant=None):
    result = {}
    if variant:
        engine, dt = variant_modules(variant)
        for label, path in (('engine', engine), ('dt', dt)):
            result[label + '_so'] = str(path)
            result[label + '_sha256'] = sha256_file(path) if Path(path).exists() else None
            result[label + '_commit'] = module_commit(path, label) if Path(path).exists() else None
    result['server_sha256'] = sha256_file(SERVER) if Path(SERVER).is_file() else None
    status_out = run(['git', '-C', str(REPO), 'rev-parse', 'HEAD'], check=False)
    result['commit'] = status_out.stdout.strip()
    dirty = run(['git', '-C', str(REPO), 'status', '--porcelain'], check=False)
    result['dirty'] = dirty.stdout.strip()
    versions = REPO / 'VERSIONS'
    result['versions'] = versions.read_text().strip() if versions.exists() else ''
    return result


BUILD_REVISION_KEYS = {'engine': 'engine_rev', 'dt': 'plugin_rev'}


def module_commit(path, label):
    info = Path(path).resolve().parent / 'BUILD_INFO'
    try:
        lines = info.read_text().splitlines()
    except OSError:
        return None
    for line in lines:
        key, _, value = line.partition(':')
        if key.strip() == BUILD_REVISION_KEYS[label]:
            value = value.strip()
            return value if re.fullmatch(r'[0-9a-f]{7,40}', value) else None
    return None


def machine():
    cpu = ''
    try:
        for line in Path('/proc/cpuinfo').read_text().splitlines():
            if line.startswith('model name'):
                cpu = line.split(':', 1)[1].strip()
                break
    except OSError:
        pass
    mem = {}
    try:
        for line in Path('/proc/meminfo').read_text().splitlines():
            key, _, value = line.partition(':')
            if key in ('MemTotal', 'MemAvailable'):
                mem[key] = value.strip()
    except OSError:
        pass
    disk = shutil.disk_usage(str(ROOT)) if ROOT.exists() else shutil.disk_usage(str(REPO))
    return {'cpu': cpu, 'cpus': os.cpu_count(), 'memory': mem,
            'disk_total': disk.total, 'disk_free': disk.free, 'loadavg': os.getloadavg()}


def write_run(command, result, meta):
    stamp = time.strftime('%Y%m%d-%H%M%S')
    variant = str(result.get('variant', 'run')).split('|')[0].replace('/', '_')
    if a.series:
        run_id = a.series + '-' + command + '-' + variant + '-r' + str(result.get('run', 0))
    else:
        run_id = command + '-' + stamp + '-' + variant + '-r' + str(result.get('run', 0))
    directory = ROOT / 'runs'
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / (run_id + '.json')
    suffix = 1
    while path.exists():
        path = directory / (run_id + '-' + str(suffix) + '.json')
        suffix += 1
    run_id = path.stem
    result['run_id'] = run_id
    payload = {'run_id': run_id, 'command': command, 'meta': dict(meta, fixture_sha256=fixture_identity()),
               'args': vars(a) | {'root': str(a.root)},
               'fingerprint': fingerprint(result.get('variant')), 'machine': machine(),
               'results': [result]}
    path.write_text(json.dumps(payload, indent=1, default=str))
    log('result', path)
    return run_id


RESUME_IGNORED = {'command', 'root', 'variants', 'runs', 'series', 'resume', 'threads_list', 'aggregations', 'big_rows', 'load'}


def fixture_identity():
    return sha256_file(FIX / 'meta.json')


def comparable_args():
    return json.loads(json.dumps(vars(a) | {'root': str(a.root)}, default=str))


def resume_candidates(path):
    found = [path] if path.exists() else []
    found += sorted(p for p in path.parent.glob(path.stem + '-*.json') if re.fullmatch(r'-\d+', p.stem[len(path.stem):]))
    return found


def compatible(path, variant, command, index):
    try:
        payload = json.loads(path.read_text())
        results = payload['results']
        recorded = payload['fingerprint']
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not isinstance(results, list) or len(results) != 1 or not isinstance(results[0], dict) or payload.get('command') != command:
        return None
    result = results[0]
    if result.get('variant') != variant or result.get('run') != index or result.get('hash_ok') is not True:
        return None
    engine, dt = variant_modules(variant)
    for label, module in (('engine', engine), ('dt', dt)):
        if not Path(module).is_file() or recorded.get(label + '_sha256') != sha256_file(module):
            return None
    if Path(SERVER).is_file() and recorded.get('server_sha256') != sha256_file(SERVER):
        return None
    if (payload.get('meta') or {}).get('fixture_sha256') != fixture_identity():
        return None
    current = comparable_args()
    recorded_args = payload.get('args') or {}
    if any(recorded_args.get(key) != value for key, value in current.items() if key not in RESUME_IGNORED):
        return None
    return result


def resumed(path, variant, command, index):
    for candidate in resume_candidates(path):
        result = compatible(candidate, variant, command, index)
        if result is not None:
            return result
    return None


def server_cmd(base, node, extra):
    port = SOURCE_PORT if node == 'source' else TARGET_PORT
    return [SERVER, '--no-defaults', '--user=root', '--datadir=' + str(base / node),
            '--socket=' + str(base / (node + '.sock')), '--pid-file=' + str(base / (node + '.pid')),
            '--log-error=' + str(base / (node + '.err')), '--bind-address=127.0.0.1', '--port=' + str(port),
            '--server-id=' + str(port), '--skip-name-resolve', '--character-set-server=utf8mb4',
            '--binlog-format=ROW', '--binlog-row-image=FULL', '--max-connections=500'] + extra


def source_extra(base):
    return ['--log-bin=' + str(base / 'source' / 'source-bin'), '--innodb-buffer-pool-size=8G',
            '--innodb-log-file-size=2G', '--innodb-flush-log-at-trx-commit=0', '--sync-binlog=0',
            '--ssl-cert=' + str(TLS / 'server-cert.pem'), '--ssl-key=' + str(TLS / 'server-key.pem'),
            '--ssl-ca=' + str(TLS / 'cacert.pem')]


def target_extra(base, variant, position, hold):
    name, *spec = variant.split('|')
    engine, cdc, flags = (spec + ['', '', ''])[:3]
    if '@' in name and not spec:
        name, _, engine = name.partition('@')
    plugin_dir = base / ('plugins-' + name)
    plugin_dir.mkdir(exist_ok=True)
    if engine:
        modules = (Path(engine), Path(cdc) if cdc else PLUGINS['new'][1])
    elif variant in PLUGINS:
        modules = PLUGINS[variant]
    else:
        raise SystemExit('variant ' + variant + ' is not known: use name|engine.so|cdc.so|flags (a base must be built from its own commit)')
    for module, link in zip(modules, ('ha_duckdb.so', 'duckdb_cdc.so')):
        path = plugin_dir / link
        if not path.exists():
            path.symlink_to(module)
    return ['--plugin-dir=' + str(plugin_dir), '--plugin-maturity=gamma', '--plugin-load-add=ha_duckdb.so',
            '--plugin-load-add=DUCKDB_CDC=duckdb_cdc.so', '--innodb-buffer-pool-size=256M',
            '--duckdb-memory-limit=' + str(16 << 30), '--duckdb-max-threads=' + str(a.duckdb_threads),
            '--duckdb-dml-in-batch=ON', '--loose-duckdb-ignore-pk=ON',
            '--duckdb-checkpoint-threshold=17179869184', '--duckdb-disabled-compression-methods=dict_fsst,fsst',
            '--duckdb-cdc-source-host=127.0.0.1', '--duckdb-cdc-source-port=' + str(SOURCE_PORT),
            '--duckdb-cdc-source-user=cdc', '--duckdb-cdc-source-password=' + PASSWORD,
            '--duckdb-cdc-source-tls-ca=' + str(TLS / 'cacert.pem'), '--duckdb-cdc-server-id=' + str(READER_ID),
            '--duckdb-cdc-source-file=' + position[0], '--duckdb-cdc-source-position=' + position[1],
            '--duckdb-cdc-database=sbtest', '--duckdb-cdc-spool-directory=' + str(base / 'target-spool'),
            '--duckdb-cdc-spool-bytes=' + str(24 << 30),
            '--duckdb-cdc-inject-workers=' + str(a.inject_workers),
            '--duckdb-cdc-apply-pipeline=' + a.pipeline,
            '--duckdb-cdc-apply-accumulate=' + a.accumulate,
            '--duckdb-cdc-native-decode=' + a.native_decode,
            '--duckdb-cdc-checkpoint-wal-bytes=' + str(a.checkpoint_wal_bytes),
            '--duckdb-cdc-vacuum-swap=' + a.vacuum_swap, '--duckdb-cdc-vacuum-every=' + str(a.vacuum_every),
            '--duckdb-cdc-batch-bytes=' + str(a.batch_bytes), '--duckdb-cdc-batch-timeout-ms=' + str(a.batch_timeout_ms),
            '--duckdb-cdc-enabled=ON', '--duckdb-cdc-apply-hold=' + ('ON' if hold else 'OFF')] + a.extra + flags.split()


def start(base, node, extra):
    cmd = server_cmd(base, node, extra)
    if a.cpus and node == 'target':
        cmd = ['taskset', '-c', a.cpus] + cmd
    logf = (base / (node + '-console.log')).open('a')
    SERVERS[node] = subprocess.Popen(cmd, stdout=logf, stderr=subprocess.STDOUT, start_new_session=True)
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        if SERVERS[node].poll() is not None:
            raise RuntimeError(node + ' exited: ' + (base / (node + '.err')).read_text()[-3000:])
        if run(client(base, node) + ['-e', 'SELECT 1'], check=False).returncode == 0:
            return
        time.sleep(0.2)
    raise TimeoutError(node)


def stop(node):
    proc = SERVERS.pop(node, None)
    if proc and proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=600)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise RuntimeError(node + ' needed SIGKILL')
        if proc.returncode:
            raise RuntimeError(node + ' exit code ' + str(proc.returncode))


def head(base):
    return sql(base, 'source', 'SHOW MASTER STATUS').split('\t')[:2]


def workload_lua(base, kind):
    lua = base / ('workload-' + kind)
    if not lua.exists():
        lua.write_text("dofile('/usr/share/sysbench/" + kind + "')\n"
                       "local original = create_table\n"
                       "function create_table(drv, con, n)\n  con:query('SET SESSION sql_log_bin=0')\n"
                       "  original(drv, con, n)\nend\n")
    return lua


def sysbench_args(lua, extra):
    return ['sysbench', str(lua), '--db-driver=mysql', '--mysql-host=127.0.0.1', '--mysql-port=' + str(SOURCE_PORT),
            '--mysql-user=bench', '--mysql-password=' + PASSWORD, '--mysql-db=sbtest', '--auto-inc=off',
            '--tables=' + str(a.tables), '--table-size=' + str(a.rows),
            '--point-selects=0', '--range-selects=off', '--index-updates=1', '--non-index-updates=1',
            '--delete-inserts=' + str(a.delete_inserts), '--mysql-ignore-errors=1213,1020,1205,1062'] + a.sysbench_extra + extra


def sysbench(base, extra, name, timeout=None):
    lua = workload_lua(base, 'oltp_read_write.lua' if name == 'prepare' or a.workload == 'write' else 'oltp_insert.lua')
    cmd = sysbench_args(lua, ['--mysql-storage-engine=innodb', '--report-interval=10'] + extra)
    r = run(cmd, timeout=timeout)
    (base / (name + '.out')).write_text(r.stdout + r.stderr)
    if 'FATAL' in r.stdout + r.stderr:
        raise RuntimeError('sysbench ' + name + ' failed, see ' + name + '.out')
    return r.stdout


def apply_target_sql(base):
    for statement in a.target_sql:
        sql(base, 'target', statement)


def validate_args():
    if a.resume and not a.series:
        raise SystemExit('--resume needs --series to find the earlier runs')
    if a.command == 'prepare' and a.target_sql:
        raise SystemExit('--target-sql applies to the target of drain, live and threads, not to prepare')


def table_order(name):
    return 'k1, k2' if name == TEXT_TABLE else 'id'


def hash_table(base, node, name):
    digest = hashlib.sha256()
    proc = subprocess.Popen(client(base, node) + ['-e', 'SELECT * FROM sbtest.' + name + ' ORDER BY ' + table_order(name)],
                            stdout=subprocess.PIPE)
    for chunk in iter(lambda: proc.stdout.read(1 << 20), b''):
        digest.update(chunk)
    proc.wait()
    if proc.returncode:
        raise RuntimeError('hashing ' + name + ' on ' + node + ' failed with exit code ' + str(proc.returncode))
    return digest.hexdigest()


def table_hash(base, node, names):
    return {name: hash_table(base, node, name) for name in names}


def fixture_tables(base, meta):
    if meta.get('table_names'):
        return list(meta['table_names'])
    listed = sql(base, 'source', "SELECT table_name FROM information_schema.tables WHERE table_schema='sbtest' "
                                 "AND table_type='BASE TABLE' ORDER BY table_name")
    return listed.split('\n') if listed else []


def check_fixture(meta, rows=False):
    for key, value in (('tables', a.tables),) + ((('rows', a.rows),) if rows else ()):
        if meta.get(key) != value:
            raise SystemExit('--' + key + ' ' + str(value) + ' does not match the fixture, which was prepared with ' +
                             str(meta.get(key)))
    if a.text_rows and not (meta.get('table_names') and TEXT_TABLE in meta['table_names']):
        raise SystemExit('the fixture has no ' + TEXT_TABLE + ' table, prepare it with --text-rows')


def wait_received(base, target_head, count=None):
    deadline = time.monotonic() + 3600
    stopped_since = None
    while time.monotonic() < deadline:
        s = status(base)
        if s.get('duckdb_cdc_state') in ('STOPPED', None):
            stopped_since = stopped_since or time.monotonic()
        else:
            stopped_since = None
        if s.get('duckdb_cdc_state') == 'ERROR' or (stopped_since and time.monotonic() - stopped_since > 30):
            raise RuntimeError('CDC state ' + str(s.get('duckdb_cdc_state')) + ': ' + str(s.get('duckdb_cdc_error')))
        reached = int(s.get('duckdb_cdc_received', 0)) >= count if count is not None else \
            [s.get('duckdb_cdc_received_file'), s.get('duckdb_cdc_received_position')] == target_head
        if reached and s.get('duckdb_cdc_buffered_records', '0') == '0':
            return s
        time.sleep(1)
    raise TimeoutError('receive')



TEXT_TABLE = 'sbtest_txt'


def text_ddl():
    return ("CREATE TABLE IF NOT EXISTS sbtest." + TEXT_TABLE +
            " (k1 VARCHAR(32) NOT NULL, k2 VARCHAR(32) NOT NULL, v INT NOT NULL, "
            "pad VARCHAR(64) NOT NULL, PRIMARY KEY (k1, k2)) ENGINE=InnoDB")


def text_key(i):
    return 'a%08d' % i, 'b%04d' % (i % 1000)


def load_text_rows(base, rows):
    sql(base, 'source', text_ddl())
    batch = 500
    for start in range(0, rows, batch):
        values = []
        for i in range(start, min(start + batch, rows)):
            k1, k2 = text_key(i)
            values.append("('%s','%s',%d,'p%062d')" % (k1, k2, i, i))
        sql(base, 'source', 'INSERT INTO sbtest.' + TEXT_TABLE + ' VALUES ' + ','.join(values))


TEXT_WRITERS = 2


def start_text_writers(base, rows, rate, state):
    stop = threading.Event()
    lock = threading.Lock()
    started = time.monotonic()
    state.setdefault('tx', 0)
    state['errors'] = 0
    state['first_error'] = ''
    state['target_rate'] = rate

    def note(error=None):
        with lock:
            if error is None:
                state['tx'] += 1
            else:
                state['errors'] += 1
                state['first_error'] = state['first_error'] or error
            state['seconds'] = round(time.monotonic() - started, 3)

    def loop(worker):
        rnd = random.Random(worker + 1)
        interval = TEXT_WRITERS / float(max(1, rate))
        next_at = time.monotonic()
        slots = max(1, rows // TEXT_WRITERS)
        while not stop.is_set():
            i = min(rows - 1, rnd.randrange(slots) * TEXT_WRITERS + worker)
            k1, k2 = text_key(i)
            key = "k1='%s' AND k2='%s'" % (k1, k2)
            op = rnd.random()
            if op < 0.7:
                statement = 'UPDATE sbtest.' + TEXT_TABLE + ' SET v=v+1 WHERE ' + key
            elif op < 0.9:
                statement = 'UPDATE sbtest.' + TEXT_TABLE + ' SET pad=REVERSE(pad) WHERE ' + key
            else:
                statement = ('START TRANSACTION; DELETE FROM sbtest.' + TEXT_TABLE + ' WHERE ' + key +
                             "; INSERT INTO sbtest." + TEXT_TABLE + " VALUES ('%s','%s',%d,'p%062d'); COMMIT" % (k1, k2, i, i))
            try:
                sql(base, 'source', statement)
                note()
            except Exception as e:
                note(str(e)[-300:])
            next_at += interval
            remaining = next_at - time.monotonic()
            if remaining > 0:
                stop.wait(remaining)
            else:
                next_at = time.monotonic()
    threads = [threading.Thread(target=loop, args=(worker,), daemon=True) for worker in range(TEXT_WRITERS)]
    for thread in threads:
        thread.start()
    return stop, threads


def text_rate(state):
    seconds = max(0.001, state.get('seconds', 0.0))
    return round(state.get('tx', 0) / seconds, 1)


def stop_text_writers(stop, threads):
    stop.set()
    for thread in threads:
        thread.join(timeout=60)


def check_text_writers(state, threads):
    alive = [thread for thread in threads if thread.is_alive()]
    if alive:
        raise RuntimeError(str(len(alive)) + ' text writers did not stop')
    if state.get('errors'):
        raise RuntimeError('the text workload failed ' + str(state['errors']) + ' times, the first: ' + state['first_error'])
    if not state.get('tx'):
        raise RuntimeError('the text workload executed no transactions')


def prepare():
    if ROOT.exists():
        raise SystemExit(str(ROOT) + ' exists; remove it first')
    base = FIX
    base.mkdir(parents=True)
    for node in ('source', 'target'):
        run(['mariadb-install-db', '--no-defaults', '--user=root', '--datadir=' + str(base / node),
             '--auth-root-authentication-method=normal', '--skip-test-db'], timeout=600)
    start(base, 'source', source_extra(base))
    sql(base, 'source', "CREATE DATABASE sbtest; CREATE USER 'bench'@'127.0.0.1' IDENTIFIED BY '" + PASSWORD +
        "'; GRANT ALL ON sbtest.* TO 'bench'@'127.0.0.1'; GRANT BINLOG ADMIN ON *.* TO 'bench'@'127.0.0.1'; CREATE USER 'cdc'@'127.0.0.1' IDENTIFIED BY '" + PASSWORD +
        "' REQUIRE SSL; GRANT REPLICATION SLAVE, REFERENCES ON *.* TO 'cdc'@'127.0.0.1'")
    log('sysbench prepare', a.tables, 'x', a.rows)
    sysbench(base, ['--threads=' + str(a.tables), 'prepare'], 'prepare', timeout=7200)
    if a.decimal_table:
        sql(base, 'source', 'SET SESSION sql_log_bin=0; ALTER TABLE sbtest.sbtest1 ADD COLUMN amount DECIMAL(10,2) NOT NULL DEFAULT 1.5')
    if a.text_rows:
        log('text-key rows', a.text_rows)
        load_text_rows(base, a.text_rows)
    position = head(base)
    log('snapshot position', position)
    start(base, 'target', target_extra(base, 'new', position, True))
    sql(base, 'target', 'CREATE DATABASE sbtest')
    for name in ['sbtest' + str(n) for n in range(1, a.tables + 1)] + ([TEXT_TABLE] if a.text_rows else []):
        ddl = sql(base, 'source', f'SHOW CREATE TABLE sbtest.{name}').split('\t', 1)[1]
        ddl = ddl.replace('ENGINE=InnoDB', 'ENGINE=DuckDB')
        sql(base, 'target', 'USE sbtest; ' + ddl)
    log('loading target')
    dump = subprocess.Popen(['mariadb-dump', '--no-defaults', '--socket=' + str(base / 'source.sock'), '-uroot',
                             '--single-transaction', '--quick', '--no-create-info', '--skip-add-locks',
                             '--skip-disable-keys', 'sbtest'], stdout=subprocess.PIPE)
    load = subprocess.run(client(base, 'target') + ['sbtest'], stdin=dump.stdout, capture_output=True, text=True)
    dump.wait()
    if dump.returncode or load.returncode:
        raise RuntimeError('load failed: ' + load.stderr[-2000:])
    if head(base) != position:
        raise RuntimeError('source moved during load')
    names = ['sbtest' + str(n) for n in range(1, a.tables + 1)] + ([TEXT_TABLE] if a.text_rows else [])
    meta = {'rows': a.rows, 'tables': a.tables, 'position': position, 'table_names': names, 'text_rows': a.text_rows}
    log('backlog workload', a.backlog_seconds, 's with', a.load_threads, 'threads, apply held')
    text_state = {'tx': 0}
    text_stop, text_threads = (start_text_writers(base, a.text_rows, a.text_rate, text_state)
                               if a.text_rows else (None, []))
    try:
        out = sysbench(base, ['--threads=' + str(a.load_threads), '--time=' + str(a.backlog_seconds), 'run'],
                       'backlog', timeout=a.backlog_seconds + 600)
    finally:
        if text_stop:
            stop_text_writers(text_stop, text_threads)
    if text_stop:
        check_text_writers(text_state, text_threads)
    meta['text_tx'] = text_state['tx']
    meta['text_rate_achieved'] = text_rate(text_state)
    meta['text_rate_target'] = a.text_rate if a.text_rows else None
    meta['backlog_sysbench'] = re.findall(r'transactions:\s+(\d+)\s+\(([\d.]+) per sec', out)
    meta['head'] = head(base)
    s = wait_received(base, meta['head'])
    meta['received'] = int(s['duckdb_cdc_received'])
    meta['applied_before'] = int(s['duckdb_cdc_applied'])
    log('received', meta['received'], 'applied', meta['applied_before'])
    stop('target')
    meta['source_hash'] = table_hash(base, 'source', names)
    stop('source')
    (base / 'meta.json').write_text(json.dumps(meta, indent=2))
    log('fixture ready', meta)


def percentile(values, percent):
    ordered = sorted(values)
    if not ordered:
        return None
    position = (len(ordered) - 1) * percent / 100.0
    lower = int(position)
    upper = min(lower + 1, len(ordered) - 1)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)


def age_stats(ages, limit):
    valid = [x for x in ages if x <= limit]
    return {'age_p50': st.median(valid) if valid else None,
            'age_p99': percentile(valid, 99),
            'age_samples': len(valid),
            'age_dropped': len(ages) - len(valid),
            'age_dropped_max': max((x for x in ages if x > limit), default=None)}


def cpu_seconds(pid):
    fields = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf('SC_CLK_TCK')


def thread_cpu(pid):
    out = {}
    for task in Path(f'/proc/{pid}/task').iterdir():
        try:
            name = (task / 'comm').read_text().strip()
            f = (task / 'stat').read_text().rsplit(')', 1)[1].split()
            sched = (task / 'schedstat').read_text().split()
        except FileNotFoundError:
            continue
        out[task.name] = (name, (int(f[11]) + int(f[12])) / os.sysconf('SC_CLK_TCK'), int(sched[1]) / 1e9)
    return out


def is_gauge(key):
    return key in GAUGES or key.startswith(GAUGE_PREFIXES)


def split_status(before, after):
    counters, gauges, resets = {}, {}, {}
    for key, value in after.items():
        if not key.startswith('duckdb_cdc_'):
            continue
        if is_gauge(key):
            gauges[key] = {'before': before.get(key), 'after': value}
            continue
        try:
            first, last = int(before.get(key, 0)), int(value)
        except (TypeError, ValueError):
            continue
        if last < first:
            resets[key] = {'before': first, 'after': last}
        elif last > first:
            counters[key] = last - first
    return counters, gauges, resets


def switch_delta(before, after):
    delta, new, exited = {}, 0, 0
    for tid, (name, vol, nonvol) in after.items():
        previous = before.get(tid)
        if previous is None or previous[0] != name:
            new += 1
            delta[tid] = (name, vol, nonvol)
        else:
            delta[tid] = (name, vol - previous[1], nonvol - previous[2])
    for tid, (name, _, _) in before.items():
        found = after.get(tid)
        if found is None or found[0] != name:
            exited += 1
    return delta, new, exited


def ctxt_switches(pid):
    out = {}
    for task in Path(f'/proc/{pid}/task').iterdir():
        try:
            status = (task / 'status').read_text()
            name = (task / 'comm').read_text().strip()
        except FileNotFoundError:
            continue
        values = {}
        for line in status.splitlines():
            key, _, value = line.partition(':')
            if key in ('voluntary_ctxt_switches', 'nonvoluntary_ctxt_switches'):
                values[key] = int(value.strip())
        if values:
            out[task.name] = (name, values.get('voluntary_ctxt_switches', 0),
                              values.get('nonvoluntary_ctxt_switches', 0))
    return out


def restore(paths):
    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)
    for name in paths:
        src = FIX / name
        if src.is_dir():
            shutil.copytree(src, WORK / name, symlinks=True)
            index = WORK / name / 'source-bin.index'
            if index.exists():
                index.write_text(index.read_text().replace(str(FIX), str(WORK)))
    for f in ('workload.lua',):
        if (FIX / f).exists():
            shutil.copy(FIX / f, WORK / f)


def _stage_share(samples):
    shares = {}
    for i in range(1, len(samples)):
        gap = samples[i][0] - samples[i - 1][0]
        stage = samples[i][2] or 'unknown'
        shares[stage] = shares.get(stage, 0.0) + gap
    total = sum(shares.values()) or 1.0
    return {k: round(100.0 * v / total, 1) for k, v in sorted(shares.items(), key=lambda kv: -kv[1])}


def drain():
    meta = json.loads((FIX / 'meta.json').read_text())
    check_fixture(meta)
    variants = a.variants.split(',')
    results = []
    order = [v for _ in range(a.runs) for v in (variants if _ % 2 == 0 else variants[::-1])]
    for i, variant in enumerate(order):
        if a.resume and a.series:
            expected = ROOT / 'runs' / (a.series + '-drain-' + variant.split('|')[0].replace('/', '_') + '-r' + str(i) + '.json')
            prior = resumed(expected, variant, 'drain', i)
            if prior:
                log('resume: reuse', prior.get('run_id'))
                results.append(prior)
                continue
        restore(['source', 'target', 'target-spool'])
        base = WORK
        start(base, 'source', source_extra(base))
        names = fixture_tables(base, meta)
        expected = table_hash(base, 'source', names)
        start(base, 'target', target_extra(base, variant, meta['position'], True))
        apply_target_sql(base)
        s = wait_received(base, meta['head'], meta['received'])
        received = int(s['duckdb_cdc_received'])
        pid = SERVERS['target'].pid
        c0, th0, t0 = cpu_seconds(pid), thread_cpu(pid), time.monotonic()
        sw0 = ctxt_switches(pid)
        counters0 = status(base)
        sql(base, 'target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')
        samples = []
        loads = []
        prev = (time.monotonic(), int(status(base)['duckdb_cdc_applied']))
        while True:
            s = status(base)
            if s.get('duckdb_cdc_state') == 'ERROR':
                raise RuntimeError(s.get('duckdb_cdc_error'))
            now = time.monotonic()
            applied = int(s['duckdb_cdc_applied'])
            samples.append((round(now - t0, 4), applied, s.get('duckdb_cdc_apply_stage', '')))
            loads.append(os.getloadavg()[0])
            if applied >= received:
                t_prev, a_prev = prev
                if applied > a_prev:
                    frac = (received - a_prev) / float(applied - a_prev)
                    t_done = t_prev + max(0.0, min(1.0, frac)) * (now - t_prev)
                else:
                    t_done = now
                break
            prev = (now, applied)
            time.sleep(a.poll_ms / 1000.0)
        t1, c1, th1 = t_done, cpu_seconds(pid), thread_cpu(pid)
        sw1 = ctxt_switches(pid)
        txns = received - meta['applied_before']
        threads = {}
        for tid, (name, cpu, wait) in th1.items():
            n0 = th0.get(tid, (name, 0.0, 0.0))
            threads[tid] = (name, round(cpu - n0[1], 2), round(wait - n0[2], 2))
        busiest = sorted(threads.values(), key=lambda x: -x[1])[:8]
        switches, switch_threads_new, switch_threads_exited = switch_delta(sw0, sw1)
        top_switches = sorted(switches.values(), key=lambda x: -(x[1] + x[2]))[:6]
        load = os.getloadavg()[0]
        counters1 = status(base)
        stage, stage_gauges, stage_resets = split_status(counters0, counters1)
        r = {'variant': variant, 'run': i, 'seconds': round(t1 - t0, 4),
             'stage_counters': stage, 'stage_gauges': stage_gauges, 'stage_counter_resets': stage_resets,
             'epoch_before': counters0.get('duckdb_cdc_status_epoch'),
             'epoch_after': counters1.get('duckdb_cdc_status_epoch'),
             'poll_resolution_s': round((samples[-1][0] - samples[-2][0]) if len(samples) > 1 else 0.0, 4),
             'apply_stages': _stage_share(samples),
             'tx_per_s': round(txns / (t1 - t0)),
             'cpu_us_per_tx': round((c1 - c0) / txns * 1e6, 1), 'busiest_threads_cpu_wait_s': busiest,
             'loadavg': load,
             'ctxt_switches': top_switches,
             'voluntary_switches': sum(v for _, v, _ in switches.values()),
             'involuntary_switches': sum(n for _, _, n in switches.values()),
             'switch_threads_new': switch_threads_new, 'switch_threads_exited': switch_threads_exited,
             'switches_complete': switch_threads_exited == 0, 'flushes': s.get('duckdb_cdc_flushes'), 'samples': samples}
        r['loadavg_series'] = {'min': round(min(loads), 2), 'mean': round(sum(loads) / len(loads), 2), 'max': round(max(loads), 2)}
        target_hashes = table_hash(base, 'target', names)
        r['table_hashes'] = {'source': expected, 'target': target_hashes}
        r['hash_ok'] = target_hashes == expected
        if not r['hash_ok']:
            raise RuntimeError('target table hashes differ from the source after ' + variant + ' run ' + str(i))
        log(variant, 'run', i, r['seconds'], 's', r['tx_per_s'], 'tx/s', r['cpu_us_per_tx'], 'us/tx',
            'load', round(load, 1), 'hash', r.get('hash_ok'), 'busiest', busiest[:4])
        r['settings'] = settings(base)
        results.append(r)
        stop('target')
        stop('source')
        write_run('drain', r, {k: meta[k] for k in ('rows', 'tables', 'received', 'applied_before')})
    summary = {}
    for v in variants:
        vals = sorted(r['tx_per_s'] for r in results if r['variant'] == v)
        cpu = sorted(r['cpu_us_per_tx'] for r in results if r['variant'] == v)
        if not vals:
            summary[v] = {'tx_per_s_median': None, 'tx_per_s_all': [], 'cpu_us_per_tx_median': None}
            continue
        summary[v] = {'tx_per_s_median': st.median(vals), 'tx_per_s_all': vals, 'cpu_us_per_tx_median': st.median(cpu)}
    log('summary', json.dumps(summary))
    (ROOT / ('drain-' + time.strftime('%Y%m%d-%H%M%S') + '-summary.json')).write_text(
        json.dumps({'command': 'drain', 'args': vars(a) | {'root': str(a.root)},
                    'fingerprint': fingerprint(), 'summary': summary,
                    'runs': [r.get('run_id') for r in results]}, indent=1, default=str))


def aggregation_seconds(base, name):
    started = time.monotonic()
    run_in_duckdb(base, 'SELECT i % 977 AS k, count(*), sum(hash(i)), max(length(s)) '
                        'FROM cdc_test.' + name + ', range(40) r(j) GROUP BY k')
    return round(time.monotonic() - started, 3)


def run_in_duckdb(base, query):
    result = sql(base, 'target', "SELECT run_in_duckdb('" + query.replace("'", "''") + "')")
    if 'Error' in result or 'error' in result:
        raise RuntimeError('run_in_duckdb failed: ' + result)


def big_table(base, rows):
    run_in_duckdb(base, 'CREATE SCHEMA IF NOT EXISTS cdc_test')
    run_in_duckdb(base, 'CREATE TABLE IF NOT EXISTS cdc_test.big AS SELECT i, repeat(\'x\', 50) AS s '
                        'FROM range(1, ' + str(rows + 1) + ') t(i)')
    run_in_duckdb(base, 'CHECKPOINT')


def threads():
    settings = [int(x) for x in a.threads_list.split(',')]
    order = [t for _ in range(a.runs) for t in (settings if _ % 2 == 0 else settings[::-1])]
    results = []
    if a.load:
        meta = json.loads((FIX / 'meta.json').read_text())
        restore(['source', 'target', 'target-spool'])
    else:
        restore(['target'])
    base = WORK
    started_source = False
    created = False
    for i, threads in enumerate(order):
        extra = ['--duckdb-max-threads=' + str(threads), '--duckdb-allow-run-in-duckdb=ON']
        if i == 0:
            if a.load:
                start(base, 'source', source_extra(base))
                started_source = True
            start(base, 'target', target_extra(base, 'new', meta['position'] if a.load else ['', '4'], False) + extra)
            apply_target_sql(base)
            if a.load:
                wait_received(base, meta['head'], meta['received'])
        else:
            stop('target')
            start(base, 'target', target_extra(base, 'new', meta['position'] if a.load else ['', '4'], False) + extra)
            apply_target_sql(base)
            if a.load:
                wait_received(base, meta['head'], meta['received'])
        if not created:
            big_table(base, a.big_rows)
            created = True
        pid = SERVERS['target'].pid
        aggregations = []
        if a.load:
            applied0 = int(status(base)['duckdb_cdc_applied'])
            lua = workload_lua(base, 'oltp_insert.lua' if a.workload == 'insert' else 'oltp_read_write.lua')
            cmd = sysbench_args(lua, ['--threads=' + str(a.load_threads), '--rate=' + str(a.rate),
                                      '--time=' + str(a.seconds), '--rand-seed=' + str(2000 + i), 'run'])
            c0, th0 = cpu_seconds(pid), thread_cpu(pid)
            sb = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            ages = []
            deadline = time.monotonic() + a.seconds + 120
            while sb.poll() is None and time.monotonic() < deadline:
                values = status(base)
                ac = int(values.get('duckdb_cdc_applied_commit_timestamp', 0))
                if ac:
                    ages.append(max(0, int(time.time()) - ac))
                if len(aggregations) < a.aggregations * 3:
                    aggregations.append((time.monotonic(), aggregation_seconds(base, 'big')))
                time.sleep(1)
            out = sb.stdout.read()
            if sb.returncode != 0 or 'FATAL' in out:
                raise RuntimeError('sysbench failed: ' + out[-500:])
            c1, th1 = cpu_seconds(pid), thread_cpu(pid)
            applied1 = int(status(base)['duckdb_cdc_applied'])
            applied = applied1 - applied0
            r = {'threads': threads, 'run': i, 'applied': applied,
                 'cpu_us_per_tx': round((c1 - c0) / max(1, applied) * 1e6, 1),
                 'aggregation_s': [x[1] for x in aggregations],
                 'loadavg': os.getloadavg()[0]}
            r.update(age_stats(ages, a.seconds + 60))
        else:
            for _ in range(a.runs * 2):
                aggregations.append((time.monotonic(), aggregation_seconds(base, 'big')))
            r = {'threads': threads, 'run': i, 'aggregation_s': [x[1] for x in aggregations],
                 'loadavg': os.getloadavg()[0]}
        log('threads', threads, 'run', i, json.dumps(r))
        results.append(r)
    stop('target')
    if started_source:
        stop('source')
    summary = {}
    for t in settings:
        rows = [r for r in results if r['threads'] == t]
        summary[str(t)] = {'aggregation_median': st.median([x for r in rows for x in r['aggregation_s']])}
        if a.load:
            summary[str(t)]['applied_median'] = st.median([r['applied'] for r in rows])
            summary[str(t)]['cpu_us_per_tx_median'] = st.median([r['cpu_us_per_tx'] for r in rows])
            summary[str(t)]['age_p50_max'] = max((r['age_p50'] for r in rows if r['age_p50'] is not None), default=None)
            summary[str(t)]['age_p99_max'] = max((r['age_p99'] for r in rows if r['age_p99'] is not None), default=None)
            summary[str(t)]['age_dropped'] = sum(r['age_dropped'] for r in rows)
    log('summary', json.dumps(summary))
    (ROOT / ('threads-' + time.strftime('%Y%m%d-%H%M%S') + '.json')).write_text(
        json.dumps({'args': vars(a) | {'root': str(a.root)}, 'results': results, 'summary': summary}, indent=1, default=str))


def reach_source_head(base, timeout):
    final = head(base)
    deadline = time.monotonic() + timeout
    while True:
        s = status(base)
        if s.get('duckdb_cdc_state') == 'ERROR':
            raise RuntimeError('CDC state ERROR while draining: ' + str(s.get('duckdb_cdc_error')))
        position = [s.get('duckdb_cdc_received_file'), s.get('duckdb_cdc_received_position')]
        if (position == final and s.get('duckdb_cdc_buffered_records', '0') == '0' and
                int(s.get('duckdb_cdc_applied', 0)) >= int(s.get('duckdb_cdc_received', 0))):
            return final
        if time.monotonic() > deadline:
            raise RuntimeError('the target did not reach the source position ' + ':'.join(final) + ' in time: ' +
                               str(position) + ' applied ' + str(s.get('duckdb_cdc_applied')) + ' received ' +
                               str(s.get('duckdb_cdc_received')))
        time.sleep(0.5)


def live():
    meta = json.loads((FIX / 'meta.json').read_text())
    check_fixture(meta, rows=True)
    variants = a.variants.split(',')
    order = [v for _ in range(a.runs) for v in (variants if _ % 2 == 0 else variants[::-1])]
    results = []
    for i, variant in enumerate(order):
        if a.resume and a.series:
            expected = ROOT / 'runs' / (a.series + '-live-' + variant.split('|')[0].replace('/', '_') + '-r' + str(i) + '.json')
            prior = resumed(expected, variant, 'live', i)
            if prior:
                log('resume: reuse', prior.get('run_id'))
                results.append(prior)
                continue
        restore(['source', 'target', 'target-spool'])
        base = WORK
        start(base, 'source', source_extra(base))
        start(base, 'target', target_extra(base, variant, meta['position'], False))
        apply_target_sql(base)
        s0 = wait_received(base, meta['head'], meta['received'])
        deadline = time.monotonic() + 600
        while int(status(base)['duckdb_cdc_applied']) < meta['received']:
            if status(base).get('duckdb_cdc_state') == 'ERROR':
                raise RuntimeError('CDC state ERROR: ' + str(status(base).get('duckdb_cdc_error')))
            if time.monotonic() > deadline:
                raise RuntimeError('the replica did not apply the stored backlog in time')
            time.sleep(0.5)
        time.sleep(3)
        pid = SERVERS['target'].pid
        c0, th0, t0 = cpu_seconds(pid), thread_cpu(pid), time.monotonic()
        applied0 = int(status(base)['duckdb_cdc_applied'])
        lua = workload_lua(base, 'oltp_insert.lua' if a.workload == 'insert' else 'oltp_read_write.lua')
        burners = []
        text_stop, text_threads = None, []
        try:
            burners = [subprocess.Popen(['taskset', '-c', a.cpus or '0-%d' % (os.cpu_count() - 1), 'python3', '-c', 'while True: pass'])
                       for _ in range(a.burn)]
            cmd = sysbench_args(lua, ['--threads=' + str(a.load_threads), '--rate=' + str(a.rate),
                                      '--time=' + str(a.seconds), '--rand-seed=' + str(1000 + i), 'run'])
            text_state = {'tx': 0}
            text_stop, text_threads = (start_text_writers(base, a.text_rows, a.text_rate, text_state)
                                       if a.text_rows else (None, []))
            sb = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            ages, loads, failed = [], [], ''
            while sb.poll() is None:
                s = status(base)
                if s.get('duckdb_cdc_state') == 'ERROR':
                    failed = str(s.get('duckdb_cdc_error'))
                    sb.kill()
                rc, ac = int(s.get('duckdb_cdc_received_commit_timestamp', 0)), int(s.get('duckdb_cdc_applied_commit_timestamp', 0))
                ages.append(max(0, int(time.time()) - ac) if ac else None)
                loads.append(os.getloadavg()[0])
                time.sleep(1)
            out = sb.stdout.read()
            if sb.returncode != 0 or 'FATAL' in out:
                raise RuntimeError('sysbench live run failed, see the run output: ' + out[-500:])
            if failed:
                raise RuntimeError('CDC state ERROR during the live run: ' + failed)
        finally:
            if text_stop:
                stop_text_writers(text_stop, text_threads)
            for burner in burners:
                burner.kill()
        if text_stop:
            check_text_writers(text_state, text_threads)
        t1, c1, th1 = time.monotonic(), cpu_seconds(pid), thread_cpu(pid)
        applied1 = int(status(base)['duckdb_cdc_applied'])
        txns = applied1 - applied0
        if txns <= 0:
            raise RuntimeError('the replica applied nothing during the live run')
        source_head = reach_source_head(base, 600)
        drained = round(time.monotonic() - t1, 3)
        threads = {}
        for tid, (name, cpu, wait) in th1.items():
            n0 = th0.get(tid, (name, 0.0, 0.0))
            threads[tid] = (name, round(cpu - n0[1], 2), round(wait - n0[2], 2))
        busiest = sorted(threads.values(), key=lambda x: -x[1])[:8]
        tps = re.findall(r'transactions:\s+(\d+)\s+\(([\d.]+) per sec', out)
        if not tps:
            raise RuntimeError('sysbench reported no transaction rate: ' + out[-300:])
        valid = [x for x in ages if x is not None]
        r = {'variant': variant, 'run': i, 'source_tps': tps, 'applied_during': txns,
             'cpu_s': round(c1 - c0, 2), 'cpu_us_per_tx': round((c1 - c0) / txns * 1e6, 1),
             'drained_seconds': drained, 'final_source_head': source_head,
             'text_rate_achieved': text_rate(text_state) if a.text_rows else None,
             'text_rate_target': a.text_rate if a.text_rows else None,
             'text_tx': text_state['tx'] if a.text_rows else None,
             'age_p50': st.median(valid) if valid else None, 'age_max': max(valid) if valid else None,
             'busiest_threads_cpu_wait_s': busiest, 'loadavg': os.getloadavg()[0]}
        names = fixture_tables(base, meta)
        source_hashes = table_hash(base, 'source', names)
        target_hashes = table_hash(base, 'target', names)
        r['table_hashes'] = {'source': source_hashes, 'target': target_hashes}
        r['hash_ok'] = source_hashes == target_hashes
        r['loadavg_series'] = {'min': round(min(loads), 2), 'mean': round(sum(loads) / len(loads), 2), 'max': round(max(loads), 2)}
        if not r['hash_ok']:
            raise RuntimeError('live run left the target different from the source')
        log(variant, 'run', i, 'source', tps, 'applied', txns, 'cpu', r['cpu_s'], 's', r['cpu_us_per_tx'], 'us/tx',
            'age p50/max', r['age_p50'], r['age_max'], 'busiest', busiest[:4])
        r['settings'] = settings(base)
        results.append(r)
        stop('target')
        stop('source')
        write_run('live', r, {k: meta[k] for k in ('rows', 'tables', 'received', 'applied_before')})
    (ROOT / ('live-' + time.strftime('%Y%m%d-%H%M%S') + '-summary.json')).write_text(
        json.dumps({'command': 'live', 'args': vars(a) | {'root': str(a.root)},
                    'fingerprint': fingerprint(), 'runs': [r.get('run_id') for r in results]},
                   indent=1, default=str))


try:
    if os.geteuid():
        raise SystemExit('run as root')
    validate_args()
    {'prepare': prepare, 'drain': drain, 'live': live, 'threads': threads}.get(a.command, lambda: None)()
finally:
    for node in list(SERVERS):
        try:
            stop(node)
        except Exception as e:
            print('stop', node, e, file=sys.stderr)
