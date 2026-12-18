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
# sysbench flags, so one workload can be narrowed without editing the script: disabling
# delete-inserts is how the cost of the DELETE path is measured on an otherwise identical mix
p.add_argument('--sysbench-extra', action='append', default=[])
# SQL run once on the target after it starts, before any measurement, so a DuckDB
# setting can be changed without editing the script
p.add_argument('--target-sql', action='append', default=[])
# How often the drain polls SHOW GLOBAL STATUS while it waits. The poll takes the
# plugin's status lock, so an aggressive interval measures the instrument as well as
# the applier; the default is fast enough for the completion instant and no faster.
p.add_argument('--poll-ms', type=float, default=10.0)
# The write mix turns deletes into a delete plus an insert. Turning that off keeps every
# other part of the mix identical and is the only clean way to price the DELETE path.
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

# Status variables that describe one flush or the last call instead of the life of the process: a
# difference of two readings is not a movement of a counter, so they never enter stage_counters.
GAUGES = {'duckdb_cdc_state', 'duckdb_cdc_apply_stage', 'duckdb_cdc_flush_keys',
          'duckdb_cdc_flush_stage_rows'}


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
    engine, cdc = (spec + ['', ''])[:2]
    if '@' in name and not spec:
        name, _, engine = name.partition('@')
    if engine:
        return Path(engine), Path(cdc)
    return PLUGINS['new']


def fingerprint(variant=None):
    result = {}
    if variant:
        engine, cdc = variant_modules(variant)
        for label, path in (('engine', engine), ('cdc', cdc)):
            result[label + '_so'] = str(path)
            result[label + '_sha256'] = sha256_file(path) if Path(path).exists() else None
            result[label + '_commit'] = module_commit(path) if Path(path).exists() else None
    status_out = run(['git', '-C', str(REPO), 'rev-parse', 'HEAD'], check=False)
    # The checkout the harness runs from. The modules of a variant are identified by their hashes and,
    # when their build directory sits inside a worktree, by the commit that worktree is at; a baseline
    # built elsewhere has neither and says so.
    result['commit'] = status_out.stdout.strip()
    dirty = run(['git', '-C', str(REPO), 'status', '--porcelain'], check=False)
    result['dirty'] = dirty.stdout.strip()
    versions = REPO / 'VERSIONS'
    result['versions'] = versions.read_text().strip() if versions.exists() else ''
    return result


def module_commit(path):
    directory = Path(path).resolve().parent
    for candidate in [directory, *directory.parents]:
        if (candidate / '.git').exists():
            out = run(['git', '-C', str(candidate), 'rev-parse', 'HEAD'], check=False)
            return out.stdout.strip() if out.returncode == 0 else None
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
    while path.exists() and not (a.series and a.resume):
        path = directory / (run_id + '-' + str(suffix) + '.json')
        suffix += 1
    run_id = path.stem
    result['run_id'] = run_id
    payload = {'run_id': run_id, 'command': command, 'meta': meta,
               'args': vars(a) | {'root': str(a.root)},
               'fingerprint': fingerprint(result.get('variant')), 'machine': machine(),
               'results': [result]}
    path.write_text(json.dumps(payload, indent=1, default=str))
    log('result', path)
    return run_id


def resumed(path, variant):
    """A finished run may be kept across a restart only when it describes the modules of this run."""
    if not path.exists():
        return False
    try:
        payload = json.loads(path.read_text())
    except ValueError:
        return False
    recorded = payload.get('fingerprint') or {}
    engine, cdc = variant_modules(variant)
    for label, module in (('engine', engine), ('cdc', cdc)):
        current = sha256_file(module) if Path(module).exists() else None
        if recorded.get(label + '_sha256') != current:
            return False
    return True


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
            '--duckdb-dml-in-batch=ON',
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


def sysbench(base, extra, name, timeout=None):
    lua = workload_lua(base, 'oltp_read_write.lua' if name == 'prepare' or a.workload == 'write' else 'oltp_insert.lua')
    cmd = ['sysbench', str(lua), '--db-driver=mysql', '--mysql-host=127.0.0.1', '--mysql-port=' + str(SOURCE_PORT),
           '--mysql-user=bench', '--mysql-password=' + PASSWORD, '--mysql-db=sbtest', '--mysql-storage-engine=innodb',
           '--auto-inc=off', '--tables=' + str(a.tables), '--table-size=' + str(a.rows),
           '--point-selects=0', '--range-selects=off', '--index-updates=1', '--non-index-updates=1',
           '--delete-inserts=' + str(a.delete_inserts), '--mysql-ignore-errors=1213,1020,1205,1062'] + a.sysbench_extra + ['--report-interval=10'] + extra
    r = run(cmd, timeout=timeout)
    (base / (name + '.out')).write_text(r.stdout + r.stderr)
    if 'FATAL' in r.stdout + r.stderr:
        raise RuntimeError('sysbench ' + name + ' failed, see ' + name + '.out')
    return r.stdout


def table_hash(base, node):
    out = {}
    for n in range(1, a.tables + 1):
        d = hashlib.sha256()
        proc = subprocess.Popen(client(base, node) + ['-e', f'SELECT * FROM sbtest.sbtest{n} ORDER BY id'],
                                stdout=subprocess.PIPE)
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b''):
            d.update(chunk)
        proc.wait()
        if proc.returncode:
            raise RuntimeError(f'hashing sbtest{n} on {node} failed with exit code {proc.returncode}')
        out[n] = d.hexdigest()
    if a.text_rows:
        d = hashlib.sha256()
        proc = subprocess.Popen(client(base, node) + ['-e', 'SELECT * FROM sbtest.' + TEXT_TABLE + ' ORDER BY k1, k2'],
                                stdout=subprocess.PIPE)
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b''):
            d.update(chunk)
        proc.wait()
        if proc.returncode:
            raise RuntimeError('hashing ' + TEXT_TABLE + ' on ' + node + ' failed')
        out[TEXT_TABLE] = d.hexdigest()
    return out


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


def start_text_writers(base, rows, rate, state):
    # The writers keep a wall-clock schedule instead of a fixed sleep: one statement costs a client
    # process, so the rate is a ceiling and state reports what was offered and for how long.
    stop = threading.Event()
    lock = threading.Lock()
    started = time.monotonic()

    def note():
        with lock:
            state['tx'] += 1
            state['seconds'] = round(time.monotonic() - started, 3)

    def loop(seed):
        rnd = random.Random(seed)
        interval = 1.0 / max(1, rate)
        next_at = time.monotonic()
        while not stop.is_set():
            i = rnd.randrange(max(1, rows))
            k1, k2 = text_key(i)
            key = "k1='%s' AND k2='%s'" % (k1, k2)
            op = rnd.random()
            try:
                if op < 0.7:
                    sql(base, 'source', 'UPDATE sbtest.' + TEXT_TABLE + ' SET v=v+1 WHERE ' + key)
                elif op < 0.9:
                    sql(base, 'source', 'UPDATE sbtest.' + TEXT_TABLE + ' SET pad=REVERSE(pad) WHERE ' + key)
                else:
                    sql(base, 'source', 'DELETE FROM sbtest.' + TEXT_TABLE + ' WHERE ' + key)
                    sql(base, 'source', "INSERT INTO sbtest." + TEXT_TABLE +
                        " VALUES ('%s','%s',%d,'p%062d')" % (k1, k2, i, i))
                note()
            except Exception:
                pass
            next_at += interval
            remaining = next_at - time.monotonic()
            if remaining > 0:
                time.sleep(min(remaining, interval))
            else:
                next_at = time.monotonic()
    threads = [threading.Thread(target=loop, args=(seed,), daemon=True) for seed in (1, 2)]
    for thread in threads:
        thread.start()
    return stop, threads


def text_rate(state):
    seconds = max(0.001, state.get('seconds', 0.0))
    return round(state.get('tx', 0) / seconds, 1)


def stop_text_writers(stop, threads):
    stop.set()
    for thread in threads:
        thread.join(timeout=5)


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
        "' REQUIRE SSL; GRANT REPLICATION SLAVE ON *.* TO 'cdc'@'127.0.0.1'")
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
    text_tables = ['sbtest' + str(n) for n in range(1, a.tables + 1)] + ([TEXT_TABLE] if a.text_rows else [])
    for name in text_tables:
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
    meta = {'rows': a.rows, 'tables': a.tables, 'position': position}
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
    meta['text_tx'] = text_state['tx']
    meta['text_rate_achieved'] = text_rate(text_state)
    meta['backlog_sysbench'] = re.findall(r'transactions:\s+(\d+)\s+\(([\d.]+) per sec', out)
    meta['head'] = head(base)
    s = wait_received(base, meta['head'])
    meta['received'] = int(s['duckdb_cdc_received'])
    meta['applied_before'] = int(s['duckdb_cdc_applied'])
    log('received', meta['received'], 'applied', meta['applied_before'])
    stop('target')
    meta['source_hash'] = table_hash(base, 'source')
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


def ctxt_switches(pid):
    # Voluntary and involuntary context switches per thread. A voluntary switch is the
    # thread blocking itself - a lock, a condition variable, a read that has to wait.
    # An involuntary one is the scheduler taking the CPU away for somebody else. Which
    # dominates is what separates a stall in our own code from a busy machine.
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
    """What the applier said it was doing at every poll, weighted by the time between polls."""
    shares = {}
    for i in range(1, len(samples)):
        gap = samples[i][0] - samples[i - 1][0]
        stage = samples[i][2] or 'unknown'
        shares[stage] = shares.get(stage, 0.0) + gap
    total = sum(shares.values()) or 1.0
    return {k: round(100.0 * v / total, 1) for k, v in sorted(shares.items(), key=lambda kv: -kv[1])}


def drain():
    meta = json.loads((FIX / 'meta.json').read_text())
    variants = a.variants.split(',')
    results = []
    order = [v for _ in range(a.runs) for v in (variants if _ % 2 == 0 else variants[::-1])]
    for i, variant in enumerate(order):
        if a.resume and a.series:
            expected = ROOT / 'runs' / (a.series + '-drain-' + variant.split('|')[0].replace('/', '_') + '-r' + str(i) + '.json')
            if resumed(expected, variant):
                log('resume: skip', expected.name)
                continue
        restore(['source', 'target', 'target-spool'])
        base = WORK
        start(base, 'source', source_extra(base))
        expected = table_hash(base, 'source')
        start(base, 'target', target_extra(base, variant, meta['position'], True))
        for statement in a.target_sql:
            sql(base, 'target', statement)
        s = wait_received(base, meta['head'], meta['received'])
        received = int(s['duckdb_cdc_received'])
        pid = SERVERS['target'].pid
        c0, th0, t0 = cpu_seconds(pid), thread_cpu(pid), time.monotonic()
        sw0 = ctxt_switches(pid)
        counters0 = status(base)
        sql(base, 'target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')
        # Completion is interpolated between two samples instead of rounded up to
        # the next poll: on a 6-second drain a 250 ms poll is a 4 % error on the
        # number the whole measurement is about. The gap between the last two
        # samples bounds the residual error, and it is reported.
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
                # linear interpolation inside the last poll interval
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
        switches = {}
        for tid, (name, vol, nonvol) in sw1.items():
            v0, n0 = sw0.get(tid, (name, vol, nonvol))[1:]
            switches[tid] = (name, vol - v0, nonvol - n0)
        top_switches = sorted(switches.values(), key=lambda x: -(x[1] + x[2]))[:6]
        load = os.getloadavg()[0]
        # the counters are cumulative: the window is the difference, and the epoch
        # proves both readings describe the same running applier
        counters1 = status(base)
        stage = {}
        for key in counters1:
            if not key.startswith('duckdb_cdc_'):
                continue
            if key in GAUGES or key.startswith('duckdb_cdc_last_') or key.startswith('duckdb_cdc_max_'):
                continue
            try:
                a0, a1 = int(counters0.get(key, 0)), int(counters1[key])
            except (TypeError, ValueError):
                continue
            if a1 - a0:
                stage[key] = a1 - a0
        r = {'variant': variant, 'run': i, 'seconds': round(t1 - t0, 4),
             'stage_counters': stage,
             'epoch_before': counters0.get('duckdb_cdc_status_epoch'),
             'epoch_after': counters1.get('duckdb_cdc_status_epoch'),
             'poll_resolution_s': round((samples[-1][0] - samples[-2][0]) if len(samples) > 1 else 0.0, 4),
             'apply_stages': _stage_share(samples),
             'tx_per_s': round(txns / (t1 - t0)),
             'cpu_us_per_tx': round((c1 - c0) / txns * 1e6, 1), 'busiest_threads_cpu_wait_s': busiest,
             'loadavg': load,
             'ctxt_switches': top_switches,
             'voluntary_switches': sum(v for _, v, _ in switches.values()),
             'involuntary_switches': sum(n for _, _, n in switches.values()), 'flushes': s.get('duckdb_cdc_flushes'), 'samples': samples}
        r['loadavg_series'] = {'min': round(min(loads), 2), 'mean': round(sum(loads) / len(loads), 2), 'max': round(max(loads), 2)}
        target_hashes = table_hash(base, 'target')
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
            if a.load:
                wait_received(base, meta['head'], meta['received'])
        else:
            stop('target')
            start(base, 'target', target_extra(base, 'new', meta['position'] if a.load else ['', '4'], False) + extra)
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
            cmd = ['sysbench', str(lua), '--db-driver=mysql', '--mysql-host=127.0.0.1', '--mysql-port=' + str(SOURCE_PORT),
                   '--mysql-user=bench', '--mysql-password=' + PASSWORD, '--mysql-db=sbtest', '--auto-inc=off',
                   '--tables=' + str(a.tables), '--table-size=' + str(a.rows), '--point-selects=0', '--range-selects=off',
                   '--index-updates=1', '--non-index-updates=1', '--delete-inserts=1',
                   '--mysql-ignore-errors=1213,1020,1205,1062'] + a.sysbench_extra + ['--threads=' + str(a.load_threads), '--rate=' + str(a.rate),
                   '--time=' + str(a.seconds), '--rand-seed=' + str(2000 + i), 'run']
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


def live():
    meta = json.loads((FIX / 'meta.json').read_text())
    variants = a.variants.split(',')
    order = [v for _ in range(a.runs) for v in (variants if _ % 2 == 0 else variants[::-1])]
    results = []
    for i, variant in enumerate(order):
        if a.resume and a.series:
            expected = ROOT / 'runs' / (a.series + '-live-' + variant.split('|')[0].replace('/', '_') + '-r' + str(i) + '.json')
            if resumed(expected, variant):
                log('resume: skip', expected.name)
                continue
        restore(['source', 'target', 'target-spool'])
        base = WORK
        start(base, 'source', source_extra(base))
        start(base, 'target', target_extra(base, variant, meta['position'], False))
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
            cmd = ['sysbench', str(lua), '--db-driver=mysql', '--mysql-host=127.0.0.1', '--mysql-port=' + str(SOURCE_PORT),
                   '--mysql-user=bench', '--mysql-password=' + PASSWORD, '--mysql-db=sbtest', '--auto-inc=off',
                   '--tables=' + str(a.tables), '--table-size=' + str(a.rows), '--point-selects=0', '--range-selects=off',
                   '--index-updates=1', '--non-index-updates=1', '--delete-inserts=1',
                   '--mysql-ignore-errors=1213,1020,1205,1062'] + a.sysbench_extra + ['--threads=' + str(a.load_threads), '--rate=' + str(a.rate),
                   '--time=' + str(a.seconds), '--rand-seed=' + str(1000 + i), 'run']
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
                # applied_commit_timestamp is a whole-second binlog timestamp, so
                # this is seconds of staleness with 1 s resolution - never report
                # it as milliseconds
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
        t1, c1, th1 = time.monotonic(), cpu_seconds(pid), thread_cpu(pid)
        applied1 = int(status(base)['duckdb_cdc_applied'])
        txns = applied1 - applied0
        if txns <= 0:
            raise RuntimeError('the replica applied nothing during the live run')
        # The run ends when sysbench stopped offering work, not when the replica caught up: the two
        # sides are compared only after the applier reached the last committed transaction, or a
        # lagging replica would be reported as a data difference.
        deadline = time.monotonic() + 600
        while True:
            s = status(base)
            if s.get('duckdb_cdc_state') == 'ERROR':
                raise RuntimeError('CDC state ERROR while draining: ' + str(s.get('duckdb_cdc_error')))
            if int(s.get('duckdb_cdc_applied', 0)) >= int(s.get('duckdb_cdc_received', 0)):
                break
            if time.monotonic() > deadline:
                raise RuntimeError('the replica did not drain the live backlog in time')
            time.sleep(0.5)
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
             'drained_seconds': drained,
             'text_rate_achieved': text_rate(text_state) if a.text_rows else None,
             'age_p50': st.median(valid) if valid else None, 'age_max': max(valid) if valid else None,
             'busiest_threads_cpu_wait_s': busiest, 'loadavg': os.getloadavg()[0]}
        source_hashes = table_hash(base, 'source')
        target_hashes = table_hash(base, 'target')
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
    {'prepare': prepare, 'drain': drain, 'live': live, 'threads': threads}.get(a.command, lambda: None)()
finally:
    for node in list(SERVERS):
        try:
            stop(node)
        except Exception as e:
            print('stop', node, e, file=sys.stderr)
