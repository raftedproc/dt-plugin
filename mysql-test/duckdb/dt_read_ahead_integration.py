import json
import time
import traceback

import cdc_plugin_integration as c

TABLES = ('t', 'u', 'big')


def configure():
    c.stop('target')
    c.COMMANDS['target'] = [arg for arg in c.COMMANDS['target']
        if not arg.startswith(('--duckdb-cdc-batch-bytes=', '--max-allowed-packet='))]
    c.COMMANDS['target'] += ['--duckdb-cdc-batch-bytes=32768', '--max-allowed-packet=16777216']
    c.start('target')
    c.enable()


def counter(name):
    return int(c.status()[name])


def hold_and_release(statements):
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=ON')
    time.sleep(0.5)
    applied = counter('duckdb_cdc_applied')
    c.sql('source', statements)
    deadline = time.monotonic() + 30
    while counter('duckdb_cdc_received') <= applied:
        if time.monotonic() > deadline:
            raise TimeoutError('the backlog was not received')
        time.sleep(0.1)
    time.sleep(1)
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')


def main():
    c.setup()
    configure()
    c.sql('source', 'CREATE TABLE cdc_test.big(id INT PRIMARY KEY, b LONGTEXT) ENGINE=InnoDB')
    c.drain('big table created', TABLES)
    runs = counter('duckdb_cdc_read_ahead_runs')
    oversized = ';'.join("INSERT INTO cdc_test.big VALUES(%d, REPEAT('%s', 100000))" % (i, chr(97 + i))
                         for i in range(1, 7))
    hold_and_release(oversized)
    c.drain('transactions larger than the batch limit', TABLES)
    c.check('oversized transactions are not read ahead', counter('duckdb_cdc_read_ahead_runs'), runs)
    c.check('oversized rows intact on the target',
            c.sql('target', 'SELECT id, LENGTH(b), LEFT(b, 1) FROM cdc_test.big ORDER BY id'),
            c.sql('source', 'SELECT id, LENGTH(b), LEFT(b, 1) FROM cdc_test.big ORDER BY id'))
    small = ';'.join('UPDATE cdc_test.t SET v=v+1 WHERE id=1' for _ in range(1500))
    hold_and_release(small)
    c.drain('small transactions behind a backlog', TABLES)
    c.check('small transactions are read ahead', counter('duckdb_cdc_read_ahead_runs') > runs, True)
    c.SUMMARY['status'] = 'pass'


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
    for handle in c.HANDLES:
        handle.close()
    (c.ROOT / 'dt-read-ahead-summary.json').write_text(json.dumps(c.SUMMARY, indent=2, sort_keys=True))
    print(json.dumps({'status': c.SUMMARY['status'], 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
