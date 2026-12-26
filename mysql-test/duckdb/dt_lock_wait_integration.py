import json
import queue
import subprocess
import threading
import time
import traceback

import cdc_plugin_integration as c


class Holder:
    def __init__(self, statement):
        self.proc = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        self.count = 0
        holders.append(self)
        self.execute(statement)

    def read(self):
        for line in self.proc.stdout:
            self.lines.put(line.rstrip('\n'))
        self.lines.put(None)

    def execute(self, sql):
        self.count += 1
        marker = 'lock_wait_' + str(self.count)
        self.proc.stdin.write(sql + "; SELECT '" + marker + "';\n")
        self.proc.stdin.flush()
        while True:
            line = self.lines.get(timeout=30)
            if line is None or line.startswith('ERROR '):
                raise RuntimeError('lock session failed: ' + repr(line))
            if line == marker:
                return

    def release(self, statement='UNLOCK TABLES'):
        self.execute(statement)
        self.close()

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=15)


def work(rounds, step):
    c.sql('source', 'USE cdc_test; ' + ''.join(
        'BEGIN; UPDATE t SET v=v+' + str(step) + ' WHERE id=' + str(1 + i % 3) +
        '; UPDATE u SET v=v+' + str(step + 1) + ' WHERE id=' + str(1 + (i + 1) % 3) + '; COMMIT; '
        for i in range(rounds)))


def counters():
    values = c.status()
    return (int(values['duckdb_cdc_apply_lock_waits']), int(values['duckdb_cdc_apply_lock_retries']),
            int(values['duckdb_cdc_apply_lock_wait_us']))


def wait_lock_wait(name, timeout=30):
    deadline = time.monotonic() + timeout
    values = {}
    while time.monotonic() < deadline:
        values = c.status()
        if values['duckdb_cdc_apply_stage'] == 'LOCK_WAIT':
            c.check(name + ' state is not ERROR while waiting', values['duckdb_cdc_state'] != 'ERROR')
            return values
        time.sleep(0.05)
    raise TimeoutError(name + ': applier never reported LOCK_WAIT: ' + repr(values))


def hold(name, seconds, applied_before):
    deadline = time.monotonic() + seconds
    seen = set()
    received = []
    while time.monotonic() < deadline:
        values = c.status()
        seen.add(values['duckdb_cdc_apply_stage'])
        received.append(int(values['duckdb_cdc_received']))
        c.check(name + ' stays RUNNING during the wait', values['duckdb_cdc_state'], 'RUNNING')
        c.check(name + ' applies nothing behind the lock', int(values['duckdb_cdc_applied']), applied_before)
        time.sleep(0.2)
    c.SUMMARY.setdefault('held_stages', {})[name] = sorted(seen)
    return values, received


def held_scenario(name, statement, seconds=8, release='UNLOCK TABLES'):
    before = counters()
    start = c.status()
    c.check(name + ' has no wait at the start', start['duckdb_cdc_apply_lock_waiting_since'], '0')
    applied = int(start['duckdb_cdc_applied'])
    rows = int(start['duckdb_cdc_row_changes'])
    holder = Holder(statement)
    try:
        work(20, 1)
        wait_lock_wait(name)
        received_before = int(c.status()['duckdb_cdc_received'])
        work(10, 3)
        values, received = hold(name, seconds, applied)
        c.check(name + ' reader keeps spooling during the wait', received[-1] > received_before)
        c.check(name + ' shows since when it waits', 0 <= time.time() - int(c.status()['duckdb_cdc_apply_lock_waiting_since']) < seconds + 60)
        during = counters()
        c.check(name + ' counts one wait', during[0], before[0] + 1)
        c.check(name + ' retries while the lock is held', during[1] - before[1] >= 2)
    finally:
        holder.release(release)
    values = c.drain(name + ' applies every row once after the lock is released')
    c.check(name + ' stage leaves LOCK_WAIT', values['duckdb_cdc_apply_stage'] != 'LOCK_WAIT')
    c.check(name + ' no wait is shown any more', c.status()['duckdb_cdc_apply_lock_waiting_since'], '0')
    c.check(name + ' counts each applied row once', int(values['duckdb_cdc_row_changes']) - rows, 2 * (20 + 10))
    after = counters()
    c.check(name + ' wait time counted', after[2] - before[2] >= (seconds - 2) * 1000000)
    c.check(name + ' no further wait after release', after[0], before[0] + 1)
    c.SUMMARY.setdefault('scenarios', {})[name] = {'before': before, 'after': after}


def native_table_lock_probe():
    before = counters()
    holder = Holder('LOCK TABLES cdc_test.t WRITE, cdc_test.u WRITE')
    seen = set()
    try:
        work(10, 19)
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            seen.add(c.status()['duckdb_cdc_apply_stage'])
            time.sleep(0.1)
    finally:
        holder.release()
    c.drain('data table lock on the native path then release applies every row once')
    c.SUMMARY['native_table_lock_probe'] = {'stages': sorted(seen), 'before': before, 'after': counters()}


def log_checks(name):
    text = c.log_text()
    c.check(name + ' warns when the wait starts', 'a lock held by another session blocks the applier' in text)
    c.check(name + ' reports the end of the wait', 'the lock wait ended after' in text)
    c.check(name + ' logs no applier error', '[ERROR] DuckDB CDC' not in text.replace('[ERROR] DuckDB CDC: merging', ''))


def stop_during_wait():
    applied = int(c.status()['duckdb_cdc_applied'])
    holder = Holder('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    try:
        work(15, 5)
        wait_lock_wait('disable during wait')
        started = time.monotonic()
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
        c.wait_state('STOPPED')
        elapsed = time.monotonic() - started
        c.SUMMARY['disable_during_wait_seconds'] = elapsed
        c.check('disable during a lock wait finishes promptly', elapsed < 8)
        c.check('disable during wait leaves no LOCK_WAIT', c.status()['duckdb_cdc_apply_stage'], 'STOPPED')
        c.check('nothing applied behind the lock', int(c.status()['duckdb_cdc_applied']), applied)
    finally:
        holder.release()
    c.enable()
    c.drain('disable during wait then enable applies every row once')

    holder = Holder('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    try:
        work(15, 7)
        wait_lock_wait('shutdown during wait')
        started = time.monotonic()
        c.stop('target')
        elapsed = time.monotonic() - started
        c.SUMMARY['shutdown_during_wait_seconds'] = elapsed
        c.check('shutdown during a lock wait finishes promptly', elapsed < 15)
    finally:
        holder.close()
    c.start('target')
    c.enable()
    c.drain('shutdown during wait then restart applies every row once')


def wait_at_enable():
    c.disable()
    work(10, 11)
    holder = Holder('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    try:
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        values = wait_lock_wait('lock held at enable')
        c.SUMMARY['enable_wait_status'] = values
        time.sleep(5)
        values = c.status()
        c.check('lock at enable never ends in ERROR', values['duckdb_cdc_state'] != 'ERROR')
        c.check('lock at enable keeps waiting', values['duckdb_cdc_apply_stage'], 'LOCK_WAIT')
    finally:
        holder.release()
    c.wait_state('RUNNING')
    c.drain('lock at enable then release applies every row once')

    c.disable()
    holder = Holder('LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    try:
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        wait_lock_wait('disable while enable waits')
        started = time.monotonic()
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
        c.wait_state('STOPPED')
        c.check('disable while enable waits finishes promptly', time.monotonic() - started < 8)
    finally:
        holder.release()
    c.enable()
    c.drain('enable after an interrupted wait applies every row once')


def ddl_under_lock():
    held_ddl('journal lock during ALTER', 'LOCK TABLES _duckdb_cdc.ddl_recovery WRITE',
             'ALTER TABLE cdc_test.t ADD COLUMN w INT NOT NULL DEFAULT 5')
    held_ddl('position lock after ALTER', 'LOCK TABLES _duckdb_cdc.checkpoints WRITE',
             'ALTER TABLE cdc_test.u ADD COLUMN w INT NOT NULL DEFAULT 6')
    held_ddl('rows then ALTER under journal lock', 'LOCK TABLES _duckdb_cdc.ddl_recovery WRITE',
             'ALTER TABLE cdc_test.t ADD COLUMN x INT NOT NULL DEFAULT 7', rows_first=True)
    c.check('DDL journal removed after lock waits',
            c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.ddl_recovery'), ['0'])


def held_ddl(name, statement, ddl, rows_first=False):
    before = counters()
    rows = 'UPDATE cdc_test.t SET v=v+13 WHERE id=2; UPDATE cdc_test.u SET v=v+17 WHERE id=3'
    holder = Holder(statement)
    try:
        if rows_first:
            work(10, 23)
        c.sql('source', ddl + '; ' + rows)
        wait_lock_wait(name)
        time.sleep(6)
        values = c.status()
        c.check(name + ' stays RUNNING', values['duckdb_cdc_state'], 'RUNNING')
        c.check(name + ' still waits for the lock', values['duckdb_cdc_apply_stage'], 'LOCK_WAIT')
        c.check(name + ' counts one wait while the lock is held', counters()[0], before[0] + 1)
    finally:
        holder.release()
    c.drain(name + ' replays the DDL and rows exactly once')
    c.check(name + ' counts one wait in all', counters()[0], before[0] + 1)


BIG_ROWS = 100000
TABLES = ('t', 'u', 'big')
ANALYTICS = {
    'aggregate join': 'SELECT COUNT(*), SUM(a.v + b.v) FROM cdc_test.big a JOIN cdc_test.big b ON a.k = b.k',
    'several tables': 'SELECT COUNT(*), SUM(t.v + u.v + big.v) FROM cdc_test.t JOIN cdc_test.u ON u.id = t.id '
                      'JOIN cdc_test.big ON big.id = t.id WHERE SLEEP(1) = 0',
}


def seed_big():
    table = ('CREATE TABLE cdc_test.big(id INT PRIMARY KEY, k INT NOT NULL, v INT NOT NULL) ENGINE=')
    fill = ('INSERT INTO cdc_test.big SELECT seq, seq % 20, seq % 1000 FROM seq_1_to_' + str(BIG_ROWS))
    c.sql('source', 'USE cdc_test; SET SESSION sql_log_bin=0; ' + table + 'InnoDB; ' + fill)
    c.sql('target', 'USE cdc_test; ' + table + 'DuckDB; ' + fill)
    c.check('analytics table seed parity', c.snapshot('target', ('big',)), c.snapshot('source', ('big',)))


class Analytics:
    def __init__(self, name, query):
        self.name = name
        self.query = query
        self.stop = threading.Event()
        self.runs = []
        self.errors = []
        self.thread = threading.Thread(target=self.loop, daemon=True)
        self.thread.start()

    def loop(self):
        while not self.stop.is_set():
            started = time.monotonic()
            result = subprocess.run(c.client('target') + ['-e', self.query], capture_output=True,
                                    text=True, timeout=120)
            if result.returncode:
                self.errors.append(result.stderr.strip())
                return
            self.runs.append(round(time.monotonic() - started, 3))

    def finish(self):
        self.stop.set()
        self.thread.join(timeout=150)
        c.check(self.name + ' reads succeed', self.errors, [])
        c.check(self.name + ' ran at least once', len(self.runs) >= 1)
        return {'runs': len(self.runs), 'longest_s': max(self.runs) if self.runs else None}


def reads_do_not_block():
    before = counters()
    snapshot = Holder('START TRANSACTION WITH CONSISTENT SNAPSHOT; SELECT SUM(v) FROM cdc_test.big; '
                      'SELECT SUM(t.v + u.v) FROM cdc_test.t JOIN cdc_test.u ON u.id = t.id')
    readers = [Analytics(name, query) for name, query in ANALYTICS.items()]
    stages, applied, behind = set(), [], []
    try:
        deadline = time.monotonic() + 15
        step = 0
        while time.monotonic() < deadline:
            step += 1
            low = 1 + (step * 20) % (BIG_ROWS - 20)
            c.sql('source', 'USE cdc_test; UPDATE big SET v=v+1 WHERE id BETWEEN ' + str(low) + ' AND ' + str(low + 19) +
                  '; UPDATE t SET v=v+1 WHERE id=1; UPDATE u SET v=v+1 WHERE id=2')
            for _ in range(5):
                values = c.status()
                stages.add(values['duckdb_cdc_apply_stage'])
                applied.append(int(values['duckdb_cdc_applied']))
                behind.append(int(values['duckdb_cdc_received']) > applied[-1])
                time.sleep(0.1)
        snapshot.execute('SELECT SUM(v) FROM cdc_test.big')
    finally:
        runs = {reader.name: reader.finish() for reader in readers}
        snapshot.execute('COMMIT')
        snapshot.close()
    advances = sum(1 for a, b in zip(applied, applied[1:]) if b > a)
    progress = applied[-1] - applied[0]
    longest_behind = run = 0
    for lagging in behind:
        run = run + 1 if lagging else 0
        longest_behind = max(longest_behind, run)
    after = counters()
    c.SUMMARY['reads'] = {'stages': sorted(stages), 'advances': advances, 'steps': step,
                          'longest_behind_samples': longest_behind,
                          'progress': progress, 'readers': runs,
                          'before': before, 'after': after}
    c.check('reads never show LOCK_WAIT', 'LOCK_WAIT' in stages, False)
    c.check('reads cause no lock wait', after[0], before[0])
    c.check('reads cause no lock retry', after[1], before[1])
    c.check('applied keeps advancing while reads run', advances >= 5)
    c.check('applied never lags received for half a second while reads run', longest_behind <= 5)
    c.check('every write step is applied during the reads', progress >= step - 2)
    c.check('the aggregate join is a long read', runs['aggregate join']['longest_s'] >= 1)
    c.check('the several table read is a long read', runs['several tables']['longest_s'] >= 2)
    c.drain('rows written while reads run are applied once', TABLES)


def ddl_behind_reader():
    before = counters()
    reader = Holder('START TRANSACTION WITH CONSISTENT SNAPSHOT; SELECT COUNT(*) FROM cdc_test.big')
    try:
        c.sql('source', 'ALTER TABLE cdc_test.big ADD COLUMN extra INT NOT NULL DEFAULT 3; '
              'UPDATE cdc_test.t SET v=v+29 WHERE id=3')
        values = wait_lock_wait('source DDL behind an open reader transaction')
        time.sleep(4)
        c.check('DDL waits while the reader holds its metadata lock',
                c.status()['duckdb_cdc_apply_stage'], 'LOCK_WAIT')
    finally:
        reader.execute('COMMIT')
        reader.close()
    c.drain('DDL applies once after the reader commits', TABLES)
    after = counters()
    c.SUMMARY['ddl_behind_reader'] = {'status': values, 'before': before, 'after': after}
    c.check('DDL behind a reader is one lock wait', after[0], before[0] + 1)


def main():
    c.setup()
    seed_big()
    c.enable()
    c.drain('initial drain', TABLES)
    reads_do_not_block()
    held_scenario('position table lock', 'LOCK TABLES _duckdb_cdc.checkpoints WRITE')
    held_scenario('global read lock', 'FLUSH TABLES WITH READ LOCK')
    held_scenario('backup stage block commit', 'BACKUP STAGE START; BACKUP STAGE BLOCK_COMMIT',
                  release='BACKUP STAGE END')
    if c.APPLY_PATH == 'legacy':
        held_scenario('target table lock', 'LOCK TABLES cdc_test.t WRITE, cdc_test.u WRITE')
    else:
        native_table_lock_probe()
    held_scenario('changed rows of another session', 'BEGIN; DELETE FROM cdc_test.t WHERE id=1; SELECT COUNT(*) FROM cdc_test.t',
                  release='ROLLBACK')
    held_scenario('long position table lock', 'LOCK TABLES _duckdb_cdc.checkpoints WRITE', seconds=25)
    log_checks('lock waits')
    stop_during_wait()
    wait_at_enable()
    ddl_under_lock()
    ddl_behind_reader()
    c.disable()
    c.SUMMARY['status'] = 'pass'


holders = []
code = 0
try:
    main()
except BaseException:
    code = 1
    c.SUMMARY['status'] = 'fail'
    c.SUMMARY['traceback'] = traceback.format_exc()
    print(c.SUMMARY['traceback'])
finally:
    for holder in holders:
        try:
            holder.close()
        except BaseException:
            pass
    for node in list(c.SERVERS):
        try:
            c.stop(node)
        except BaseException:
            code = 1
    for handle in c.HANDLES:
        handle.close()
    (c.ROOT / 'dt-lock-wait-summary.json').write_text(json.dumps(c.SUMMARY, indent=2, sort_keys=True))
    print(json.dumps({'status': c.SUMMARY['status'], 'artifacts': str(c.ROOT)}))
raise SystemExit(code)
