import json
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c


def configure(timeout, size):
    c.stop('target')
    c.COMMANDS['target'] = [arg for arg in c.COMMANDS['target']
        if not arg.startswith(('--duckdb-cdc-spool-group-timeout-ms=', '--duckdb-cdc-spool-group-bytes='))]
    c.COMMANDS['target'] += ['--duckdb-cdc-spool-group-timeout-ms=' + str(timeout),
                             '--duckdb-cdc-spool-group-bytes=' + str(size)]
    c.start('target')
    c.enable()


def rows(node, table):
    return c.sql(node, 'SELECT id,v FROM cdc_test.' + table + ' ORDER BY id')


def checkpoint():
    return c.sql('target', 'SELECT sequence,file,position FROM _duckdb_cdc.checkpoints')


class Lock:
    def __init__(self, statement):
        self.proc = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, bufsize=1)
        self.proc.stdin.write(statement + "; SELECT 'locked';\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if line.strip() == 'locked':
                return
            if not line or line.startswith('ERROR '):
                raise RuntimeError('lock session failed: ' + repr(line))

    def release(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)


SOURCE_WORK = ('USE cdc_test; UPDATE t SET v=v+1 WHERE id=1; UPDATE u SET v=v+1 WHERE id=2; '
               "XA START 'dt_stop'; UPDATE t SET v=v+100 WHERE id=3; XA END 'dt_stop'; "
               "XA PREPARE 'dt_stop'; XA COMMIT 'dt_stop'")


def wait_error(message, deadline_seconds=20):
    deadline = time.monotonic() + deadline_seconds
    values = c.status(True)
    while message not in values.get('duckdb_cdc_error', ''):
        if time.monotonic() > deadline:
            raise AssertionError('error was not published: ' + repr(values))
        time.sleep(0.1)
        values = c.status(True)
    return values


def check_applied_once(label, before_t3):
    c.check(label + ': preceding t rows applied exactly once', rows('target', 't')[:2], rows('source', 't')[:2])
    c.check(label + ': preceding u rows applied exactly once', rows('target', 'u'), rows('source', 'u'))
    c.check(label + ': XA row not applied', rows('target', 't')[2], before_t3)


def stop_during_lock():
    configure(60000, 64 << 20)
    c.wait_state('RUNNING')
    time.sleep(0.5)
    before_t3 = rows('target', 't')[2]
    lock = Lock('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    try:
        waits = int(c.status()['duckdb_cdc_apply_lock_waits'])
        c.sql('source', SOURCE_WORK)
        wait_error('XA is unsupported')
        deadline = time.monotonic() + 20
        while int(c.status(True)['duckdb_cdc_apply_lock_waits']) <= waits:
            if time.monotonic() > deadline:
                raise AssertionError('applier did not wait for the lock')
            time.sleep(0.1)
        time.sleep(3)
        values = c.status(True)
        c.check('lock after reader stop: backlog still waits', int(values['duckdb_cdc_received']) >
                int(values['duckdb_cdc_applied']), True)
        c.check('lock after reader stop: the applier keeps retrying', int(values['duckdb_cdc_apply_lock_retries']) > 1, True)
    finally:
        lock.release()
    values = c.wait_state('ERROR', allow_error=True)
    c.SUMMARY['lock_stop'] = values
    c.check('lock after reader stop: original reader error', 'XA is unsupported' in values['duckdb_cdc_error'], True)
    c.check('lock after reader stop: nothing received is left unapplied', values['duckdb_cdc_received'],
            values['duckdb_cdc_applied'])
    check_applied_once('lock after reader stop', before_t3)


def stop_during_hold():
    configure(60000, 64 << 20)
    c.wait_state('RUNNING')
    time.sleep(0.5)
    before_t3 = rows('target', 't')[2]
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=ON')
    time.sleep(0.5)
    applied = c.status()['duckdb_cdc_applied']
    c.sql('source', SOURCE_WORK)
    values = wait_error('XA is unsupported')
    c.SUMMARY['hold_stop'] = values
    c.check('hold: the failure is visible while applying is held', 'XA is unsupported' in values['duckdb_cdc_error'], True)
    c.check('hold: backlog is kept', int(values['duckdb_cdc_received']) > int(applied), True)
    c.check('hold: nothing applied', values['duckdb_cdc_applied'], applied)
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('hold: backlog applied after release', values['duckdb_cdc_received'], values['duckdb_cdc_applied'])
    check_applied_once('hold', before_t3)


def until(name, condition):
    deadline = time.monotonic() + 30
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError(name)
        time.sleep(0.01)


def off_and_on():
    for round_number in range(4):
        lock = Lock('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
        c.sql('source', f'INSERT INTO cdc_test.u VALUES({700 + round_number},1)')
        until('the applier is applying', lambda: c.status()['duckdb_cdc_apply_stage'] == 'APPLYING')
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
        until('the reader has stopped', lambda: c.status()['duckdb_cdc_source_connected'] == '0')
        c.check('the applier is still in its statement', c.status()['duckdb_cdc_apply_stage'], 'APPLYING')
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        lock.release()
        c.sql('source', f'INSERT INTO cdc_test.u VALUES({800 + round_number},1)')
        c.drain(f'changes after a quick OFF and ON {round_number + 1}')


def stop_keeps_preceding(label):
    before_t3 = rows('target', 't')[2]
    groups = int(c.status()['duckdb_cdc_spool_groups'])
    c.sql('source', 'USE cdc_test; UPDATE t SET v=v+1 WHERE id=1; UPDATE u SET v=v+1 WHERE id=2; '
          "XA START 'dt_stop'; UPDATE t SET v=v+100 WHERE id=3; XA END 'dt_stop'; "
          "XA PREPARE 'dt_stop'; XA COMMIT 'dt_stop'")
    values = c.wait_state('ERROR', allow_error=True)
    c.SUMMARY[label] = {'status': values, 'groups_before': groups}
    c.check(label + ': stops on XA', 'XA is unsupported' in values['duckdb_cdc_error'])
    c.check(label + ': preceding rows were still buffered when the reader stopped',
            int(values['duckdb_cdc_spool_groups']), groups + 1)
    c.check(label + ': nothing received is left unapplied', values['duckdb_cdc_received'],
            values['duckdb_cdc_applied'])
    c.check(label + ': preceding t rows applied', rows('target', 't')[:2], rows('source', 't')[:2])
    c.check(label + ': preceding u rows applied', rows('target', 'u'), rows('source', 'u'))
    c.check(label + ': XA row not applied', rows('target', 't')[2], before_t3)
    stopped_at = checkpoint()
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.stop('target')
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': restart stops on the same XA', 'XA is unsupported' in values['duckdb_cdc_error'])
    c.check(label + ': restart keeps the checkpoint before the XA', checkpoint(), stopped_at)
    c.check(label + ': restart keeps the preceding rows', rows('target', 'u'), rows('source', 'u'))
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)


def main():
    c.setup()
    c.enable()
    c.drain('initial drain')
    scenario = sys.argv[1]
    if scenario == 'stop':
        configure(60000, 64 << 20)
        c.wait_state('RUNNING')
        time.sleep(0.5)
        stop_keeps_preceding('reader stop')
    elif scenario == 'lock':
        stop_during_lock()
    elif scenario == 'restart':
        off_and_on()
    elif scenario == 'hold':
        stop_during_hold()
    else:
        raise SystemExit('unknown scenario ' + scenario)
    c.SUMMARY['status'] = 'pass'


SCENARIOS = ('stop', 'lock', 'hold', 'restart')
if len(sys.argv) == 1:
    failed = [name for name in SCENARIOS
              if subprocess.run([sys.executable, '-B', __file__, name]).returncode]
    raise SystemExit(1 if failed else 0)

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
    (c.ROOT / ('dt-reader-stop-' + sys.argv[1] + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=2, sort_keys=True))
    print(json.dumps({'status': c.SUMMARY['status'], 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
