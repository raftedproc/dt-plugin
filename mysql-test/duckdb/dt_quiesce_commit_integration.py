import json
import os
import time
import traceback

import cdc_plugin_integration as c

MARKER = c.ROOT / 'inject-fail'
HOLD = c.ROOT / 'apply-hold'
os.environ['DUCKDB_DT_TEST_INJECT_SLEEP'] = str(MARKER)
os.environ['DUCKDB_DT_TEST_APPLY_SLEEP'] = str(HOLD)
os.environ['DUCKDB_DT_TEST_COMMIT_SLEEP_US'] = '5000000'


def checkpoint():
    return c.sql('target', 'SELECT file,position FROM _duckdb_cdc.checkpoints')


def values(node):
    return c.sql(node, 'SELECT id,v FROM cdc_test.t ORDER BY id')


def main():
    c.setup()
    c.enable()
    c.drain('initial drain')
    c.sql('source', 'UPDATE cdc_test.t SET v=v+7 WHERE id=1')
    head = c.source_head()
    time.sleep(1.6)
    MARKER.write_text('0 fail')
    HOLD.write_text('3000000')
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1 WHERE id=2')
    for _ in range(200):
        if not MARKER.exists():
            break
        time.sleep(0.05)
    c.check('injection began', not MARKER.exists())
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    state = c.wait_state('STOPPED', allow_error=True)
    c.SUMMARY['stopped'] = state
    c.check('first transaction is committed', values('target')[0], values('source')[0])
    c.check('checkpoint row is the first transaction', checkpoint(), ['\t'.join(head)])
    c.check('applied position follows the committed checkpoint',
            (state['duckdb_cdc_applied_file'], state['duckdb_cdc_applied_position']), (head[0], head[1]))
    c.check('shutdown failure is reported', bool(state['duckdb_cdc_error']))
    c.enable()
    c.drain('resume after the stop')
    c.check('transactions are applied exactly once', values('target'), values('source'))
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
    (c.ROOT / 'dt-quiesce-commit-summary.json').write_text(json.dumps(c.SUMMARY, indent=2, sort_keys=True))
    print(json.dumps({'status': c.SUMMARY['status'], 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
