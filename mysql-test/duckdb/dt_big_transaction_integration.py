import json
import os
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c

COMPARE = ("SELECT COUNT(*),IFNULL(SUM(id),0),IFNULL(SUM(a),0),IFNULL(BIT_XOR(CRC32(CONCAT(id,'-',a,s))),0) FROM cdc_test.")
FILES = ('transaction-', 'prepared-')


def prepare():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TABLE cdc_test.b(id INT PRIMARY KEY, a INT, s VARCHAR(200)); '
          'CREATE TABLE cdc_test.k(id INT PRIMARY KEY, b INT, FOREIGN KEY(b) REFERENCES cdc_test.b(id) ON DELETE CASCADE)')
    c.sql('target', 'CREATE TABLE cdc_test.b(id INT PRIMARY KEY, a INT, s VARCHAR(200)) ENGINE=DuckDB; '
          'CREATE TABLE cdc_test.k(id INT PRIMARY KEY, b INT) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
    c.enable()


def files():
    return sorted(name for name in os.listdir(c.ROOT / 'spool') if name.startswith(FILES))


def same(label, *tables):
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
    c.drain(label, timeout=300)
    for table in tables:
        c.check(f'{label}: {table}', c.sql('target', COMPARE + table), c.sql('source', COMPARE + table))
    c.check(label + ': no file is left', files(), [])


def big():
    prepare()
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,seq%1000,REPEAT(CHAR(65+seq%26),180) FROM seq_1_to_400000")
    same('a transaction of 80 MB', 'b')
    c.check('it had a file of its own', 'is kept in a file of its own' in c.log_text())
    c.sql('source', 'USE cdc_test; INSERT INTO k SELECT seq,seq FROM seq_1_to_1000; START TRANSACTION; UPDATE b SET a=a+1; '
          'SAVEPOINT x; DELETE FROM b WHERE id%3=0; ROLLBACK TO x; DELETE FROM b WHERE id%5=0; COMMIT')
    same('changes with a savepoint and a cascade', 'b')
    c.check('the cascade', c.sql('target', 'SELECT COUNT(*),SUM(b) FROM cdc_test.k'), c.sql('source', 'SELECT COUNT(*),SUM(b) FROM cdc_test.k'))
    c.sql('source', 'USE cdc_test; CREATE TABLE n(PRIMARY KEY(id)) AS SELECT * FROM b')
    same('CREATE TABLE with many rows', 'n')
    c.sql('source', "USE cdc_test; START TRANSACTION; DELETE FROM b; INSERT INTO n SELECT id+1000000,a,s FROM n WHERE id%2=0; ROLLBACK; "
          "START TRANSACTION; INSERT INTO n SELECT id+2000000,a,REPEAT('z',200) FROM n; DELETE FROM n WHERE id<2000000; COMMIT")
    same('one more', 'b', 'n')


def wide_row():
    c.setup()
    c.sql('source', 'SET GLOBAL max_allowed_packet=268435456')
    c.sql('target', 'SET GLOBAL max_allowed_packet=134217728')
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE l(id INT PRIMARY KEY, n INT, v LONGBLOB); INSERT INTO l VALUES(1,1,REPEAT('q',40000000)); UPDATE l SET n=2")
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1')
    c.drain('a change of one row that takes 80 MB', ('t',), timeout=120)
    text = 'SELECT id,n,LENGTH(v),MD5(v) FROM cdc_test.l'
    c.check('the row', c.sql('target', text), c.sql('source', text))


def kill():
    prepare()
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,seq%1000,REPEAT('x',180) FROM seq_1_to_600000")
    for pause in (0.5, 1.5, 3):
        time.sleep(pause)
        c.SERVERS['target'].kill()
        c.SERVERS['target'].wait()
        c.start('target')
        c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
        c.enable()
    same('after kills in the middle', 'b')
    c.sql('source', "UPDATE cdc_test.b SET a=a+1")
    time.sleep(1.5)
    c.disable()
    c.enable()
    same('after OFF and ON in the middle', 'b')


def xa():
    prepare()
    name = "'" + 'g' * 64 + "','" + 'b' * 64 + "',7"
    c.sql('source', f"USE cdc_test; INSERT INTO b VALUES(1,1,'a'),(2,2,'b'); INSERT INTO k VALUES(1,1),(2,2); XA START {name}; "
          f"INSERT INTO b VALUES(3,3,'c'); DELETE FROM b WHERE id=1; XA END {name}; XA PREPARE {name}")
    c.sql('source', "INSERT INTO cdc_test.b VALUES(10,1,'z')")
    c.drain('a prepared transaction')
    c.check('its rows wait', c.sql('target', 'SELECT id FROM cdc_test.b ORDER BY id'), ['1', '2', '10'])
    c.check('they wait in a file', len(files()), 1)
    c.stop('target')
    c.start('target')
    c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
    c.enable()
    c.sql('source', f'XA COMMIT {name}')
    same('XA COMMIT after a restart', 'b')
    c.check('its cascade', c.sql('target', 'SELECT id FROM cdc_test.k'), ['2'])
    c.sql('source', "USE cdc_test; XA START 'q'; DELETE FROM b; XA END 'q'; XA PREPARE 'q'")
    c.sql('source', "XA ROLLBACK 'q'")
    same('XA ROLLBACK', 'b')
    c.sql('source', "USE cdc_test; XA START 'r'; INSERT INTO b VALUES(20,1,'r'); XA END 'r'; XA COMMIT 'r' ONE PHASE")
    same('one phase', 'b')
    c.disable()
    c.sql('source', "USE cdc_test; XA START 'w'; INSERT INTO b VALUES(30,1,'w'); XA END 'w'; XA PREPARE 'w'")
    c.sql('source', "XA COMMIT 'w'; UPDATE cdc_test.b SET a=a+1")
    c.enable()
    same('while the transfer was off', 'b')


SCENARIOS = {'big': big, 'wide_row': wide_row, 'kill': kill, 'xa': xa}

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
    (c.ROOT / ('dt-big-transaction-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
