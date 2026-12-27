import json
import subprocess
import sys
import threading
import time
import traceback

import cdc_plugin_integration as c


def stopped(label, message):
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': ' + values['duckdb_cdc_error'], message in values['duckdb_cdc_error'])


def until(name, condition, timeout=30):
    deadline = time.monotonic() + timeout
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError(name)
        time.sleep(0.05)


def waiting():
    values = c.status()
    return values['duckdb_cdc_apply_stage'] == 'LOCK_WAIT' and int(values['duckdb_cdc_apply_lock_retries']) > 0


def roomy():
    c.sql('target', 'SET GLOBAL max_allowed_packet=134217728')


def restart_while_waiting(setting=None):
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.stop('target')
    c.start('target')
    roomy()
    if setting:
        c.sql('target', setting)
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')


def conflict():
    c.setup()
    c.sql('source', 'USE cdc_test; INSERT INTO t SELECT seq,seq FROM seq_100_to_1099')
    roomy()
    c.enable()
    c.drain('initial drain')
    finished = threading.Event()

    def other_session():
        while not finished.is_set():
            c.run(c.client('target') + ['-e', 'SET SESSION sql_log_bin=0; UPDATE cdc_test.t SET v=v+1000'])

    def changed_and_waiting():
        c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
        return waiting() and 'another session changes the same rows' in c.status()['duckdb_cdc_error']

    writers = [threading.Thread(target=other_session) for _ in range(3)]
    for writer in writers:
        writer.start()
    try:
        until('a write conflict with another session', changed_and_waiting, timeout=60)
        restart_while_waiting()
    finally:
        finished.set()
        for writer in writers:
            writer.join()
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
    c.drain('after the other session stopped writing', timeout=60)


def memory():
    c.setup()
    table = 'CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(2000))'
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + table)
    c.sql('target', table + ' ENGINE=DuckDB')
    roomy()
    c.enable()
    small = 'SET GLOBAL duckdb_memory_limit=4194304'
    c.sql('target', small)
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,CONCAT(seq,REPEAT('x',1900)) FROM seq_1_to_20000")
    until('a shortage of memory', waiting)
    c.check('the reason is shown', 'duckdb_memory_limit' in c.status()['duckdb_cdc_error'])
    restart_while_waiting(small)
    until('the shortage again after a restart', waiting)
    c.sql('target', 'SET GLOBAL duckdb_memory_limit=536870912')
    c.drain('after memory was added', ('t', 'b'), timeout=60)
    c.sql('target', small)
    c.sql('source', "USE cdc_test; BEGIN; UPDATE b SET v=CONCAT(v,'y') WHERE id%2=0; DELETE FROM b WHERE id%3=0; "
                    "UPDATE t SET v=v+1; COMMIT")
    until('a shortage of memory while rows change and go', waiting)
    c.check('the reason is shown again', 'duckdb_memory_limit' in c.status()['duckdb_cdc_error'])
    c.sql('target', 'SET GLOBAL duckdb_memory_limit=536870912')
    c.drain('updates and deletes after memory was added', ('t', 'b'), timeout=60)


def reader_stopped():
    c.setup()
    table = 'CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(2000))'
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + table)
    c.sql('target', table + ' ENGINE=DuckDB')
    roomy()
    c.enable()
    c.drain('initial drain', ('t', 'b'))
    c.sql('target', 'SET GLOBAL duckdb_memory_limit=4194304')
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,CONCAT(seq,REPEAT('x',1900)) FROM seq_1_to_20000; "
                    "XA START 'x'; INSERT INTO t VALUES(70,70); XA END 'x'; XA PREPARE 'x'; XA COMMIT 'x'")

    def both():
        error = c.status(True)['duckdb_cdc_error']
        return 'XA is unsupported' in error and 'duckdb_memory_limit' in error

    until('the reader error and the reason of the wait', both)
    time.sleep(1)
    c.check('the reader error stays during the wait', both())
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=ON')
    until('the wait ends', lambda: c.status(True)['duckdb_cdc_apply_lock_waiting_since'] == '0')
    time.sleep(1)
    values = c.status(True)
    c.check('rows are left to apply', int(values['duckdb_cdc_received']) > int(values['duckdb_cdc_applied']))
    c.check('the reader error stays after the wait: ' + values['duckdb_cdc_error'],
            'XA is unsupported' in values['duckdb_cdc_error'])
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('target', 'SET GLOBAL duckdb_memory_limit=536870912; SET GLOBAL duckdb_cdc_apply_hold=OFF')
    lock = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        lock.stdin.write("LOCK TABLES _duckdb_cdc.checkpoints WRITE; SELECT 'locked';\n")
        lock.stdin.flush()
        c.check('the position table is locked', lock.stdout.readline().strip(), 'locked')
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        until('a wait while the applier opens', waiting)
        error = c.status(True)['duckdb_cdc_error']
        c.check('the reader error of the previous run is gone: ' + error, 'XA is unsupported' in error, False)
    finally:
        lock.stdin.close()
        lock.wait(timeout=10)
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)


def source_cut():
    c.setup()
    c.enable()
    c.drain('initial drain')

    def shown():
        return c.status()['duckdb_cdc_error']

    def both():
        source, joined, target = shown().partition('; the applier also waits: ')
        return bool(source and joined and 'errno 1205' in target)

    def only_the_lock():
        error = shown()
        return 'errno 1205' in error and 'also waits' not in error

    lock = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        lock.stdin.write("LOCK TABLES _duckdb_cdc.checkpoints WRITE; SELECT 'locked';\n")
        lock.stdin.flush()
        c.check('the position table is locked', lock.stdout.readline().strip(), 'locked')
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(50,1)')
        until('a wait for the lock', only_the_lock)
        c.stop('source')
        until('the reason of the source before the reason of the lock', both)
        c.start('source')
        until('the source is back and the reason of the lock stays', only_the_lock)
        time.sleep(1)
        c.check('the reason of the lock stays: ' + shown(), only_the_lock())
    finally:
        lock.stdin.close()
        lock.wait(timeout=10)
    c.drain('after the lock was released')
    c.check('no reason is left', shown(), '')


def big():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(1000))')
    c.sql('target', 'CREATE TABLE cdc_test.b(id INT PRIMARY KEY, v VARCHAR(1000)) ENGINE=DuckDB')
    c.enable()
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,REPEAT('x',1000) FROM seq_1_to_100")
    if c.APPLY_PATH == 'legacy':
        stopped('a statement over the packet limit', 'too big for max_allowed_packet')
        c.check('no part of it is applied', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.b'), ['0'])
        c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
        c.wait_state('STOPPED', allow_error=True)
        c.enable()
    c.drain('a statement larger than max_allowed_packet', ('t', 'b'))


SCENARIOS = {'conflict': conflict, 'memory': memory, 'reader_stopped': reader_stopped, 'source_cut': source_cut, 'big': big}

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
    (c.ROOT / ('dt-waits-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
