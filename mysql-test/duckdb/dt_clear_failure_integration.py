import json
import os
import traceback

import cdc_plugin_integration as c

MARKER = c.ROOT / 'clear-fail'
os.environ['DUCKDB_DT_TEST_CLEAR_FAIL'] = str(MARKER)


def checkpoint():
    return c.sql('target', 'SELECT file,position FROM _duckdb_cdc.checkpoints')


def values(node):
    return c.sql(node, 'SELECT id,v FROM cdc_test.t ORDER BY id')


def main():
    c.setup()
    c.enable()
    c.drain('initial drain')
    before = c.status()
    MARKER.write_text('1')
    c.sql('source', 'UPDATE cdc_test.t SET v=v+5 WHERE id=1')
    head = c.source_head()
    state = c.wait_state('ERROR', allow_error=True)
    c.SUMMARY['failed_cleanup'] = state
    c.check('cleanup failure is reported', 'stage cleanup failed' in state['duckdb_cdc_error'])
    c.check('injection marker was consumed', not MARKER.exists())
    c.check('data is committed', values('target'), values('source'))
    c.check('checkpoint row moved with the data', checkpoint(), ['\t'.join(str(x) for x in head)])
    c.check('applied position is published', (state['duckdb_cdc_applied_file'], state['duckdb_cdc_applied_position']),
            (head[0], head[1]))
    c.check('received equals applied', state['duckdb_cdc_received'], state['duckdb_cdc_applied'])
    c.check('flush is counted as committed', int(state['duckdb_cdc_flushes']), int(before['duckdb_cdc_flushes']) + 1)
    c.check('committed flush is not a failure', state['duckdb_cdc_flush_failures'], before['duckdb_cdc_flush_failures'])
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.enable()
    c.drain('resume after cleanup failure')
    c.check('row is not applied twice', values('target'), values('source'))
    c.stop('target')
    c.start('target')
    c.enable()
    c.drain('restart after cleanup failure')
    c.check('checkpoint survives restart', checkpoint(), ['\t'.join(str(x) for x in head)])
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
    (c.ROOT / 'dt-clear-failure-summary.json').write_text(json.dumps(c.SUMMARY, indent=2, sort_keys=True))
    print(json.dumps({'status': c.SUMMARY['status'], 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
