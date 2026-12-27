import json
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c


def stopped(label, message):
    values = c.wait_state('ERROR', allow_error=True)
    c.check(label + ': ' + values['duckdb_cdc_error'], message in values['duckdb_cdc_error'])


def wide():
    c.setup()
    c.enable()
    names = ', '.join(f'c{i} INT' for i in range(40))
    c.sql('source', f'USE cdc_test; CREATE TABLE f(id INT PRIMARY KEY, {names}); INSERT INTO f(id,c1) VALUES(1,1); INSERT INTO f(id) VALUES(2),(3); '
          'UPDATE f SET c39=5 WHERE id=2; UPDATE f SET c39=NULL,c1=NULL; DELETE FROM f WHERE id=1; BEGIN; INSERT INTO f(id) VALUES(4); '
          'DELETE FROM f WHERE id=3; COMMIT')
    c.drain('rows with fewer bytes than columns', ('t', 'f'))


def lost():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.i(id INT PRIMARY KEY, v VARCHAR(200)) ENGINE=MyISAM; '
          'SET GLOBAL binlog_stmt_cache_size=4096; SET GLOBAL max_binlog_stmt_cache_size=4096')
    c.enable()
    result = c.run(c.client('source') + ['-e', "USE cdc_test; INSERT INTO i SELECT seq,REPEAT('y',200) FROM seq_1_to_200"])
    c.check('the source cannot log the statement', 'max_binlog_stmt_cache_size' in result.stderr)
    stopped('a report of lost changes', 'lost changes; take a new snapshot')


def packed():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v VARCHAR(2000))')
    c.sql('target', 'CREATE TABLE cdc_test.p(id INT PRIMARY KEY, v VARCHAR(2000)) ENGINE=DuckDB')
    c.sql('source', 'SET GLOBAL log_bin_compress=ON; SET GLOBAL log_bin_compress_min_len=256')
    c.enable()
    c.sql('source', "INSERT INTO cdc_test.p VALUES(1,'short')")
    c.drain('small changes of a source that compresses its log', ('t', 'p'))
    c.sql('source', "INSERT INTO cdc_test.p VALUES(2,REPEAT('x',2000))")
    stopped('a compressed row event', 'log_bin_compress=OFF')
    c.check('nothing of it is applied', c.sql('target', 'SELECT id FROM cdc_test.p'), ['1'])
    c.check('the source wrote a compressed row event', 'rows_compressed' in ' '.join(c.sql(
        'source', "SHOW BINLOG EVENTS IN '" + c.sql('source', 'SHOW MASTER STATUS')[0].split()[0] + "'")).lower())


def packed_statement():
    c.setup()
    c.sql('source', 'SET GLOBAL log_bin_compress=ON; SET GLOBAL log_bin_compress_min_len=256')
    c.enable()
    c.sql('source', "CREATE TABLE cdc_test.z(id INT PRIMARY KEY) COMMENT='" + 'q' * 600 + "'")
    stopped('a compressed statement', 'log_bin_compress=OFF')
    c.check('the table is not created', c.sql('target', "SHOW TABLES IN cdc_test LIKE 'z'"), [])


def shortname():
    start = c.start
    check = c.check

    def renamed(node, extra=None):
        if extra is not None and node == 'source':
            extra = [flag if not flag.startswith('--log-bin=') else '--log-bin=' + str(c.ROOT / 'a') for flag in extra]
        start(node, extra)

    c.start = renamed
    c.check = lambda name, actual, expected=True: check(
        name, actual, 'a.000001' if name == 'initial source binlog' else expected)
    c.setup()
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(50,5)')
    c.drain('a short name of the binary log')
    c.sql('source', 'FLUSH BINARY LOGS; INSERT INTO cdc_test.t VALUES(51,5)')
    c.drain('after a rotation')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=OFF')
    c.wait_state('STOPPED', allow_error=True)
    c.sql('source', 'FLUSH BINARY LOGS; INSERT INTO cdc_test.t VALUES(52,5)')
    c.enable()
    c.drain('a rotation while the data transfer was off')


SCENARIOS = {'wide': wide, 'packed': packed, 'packed_statement': packed_statement, 'lost': lost, 'shortname': shortname}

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
    (c.ROOT / ('dt-source-events-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
