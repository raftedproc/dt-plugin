import json
import os
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c

COMPARE = ("SELECT COUNT(*),IFNULL(SUM(id),0),IFNULL(SUM(a),0),IFNULL(SUM(LENGTH(CONCAT(id,'-',a,s))),0),IFNULL(SUM(ASCII(s)),0),IFNULL(SUM(id%1000*a),0) FROM cdc_test.")
FILES = ('transaction-',)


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
    c.sql('source', "USE cdc_test; START TRANSACTION; DELETE FROM b; INSERT INTO b SELECT seq,seq%999,REPEAT(CHAR(65+seq%25),180) "
          'FROM seq_1_to_400000; COMMIT')
    same('a table reloaded in one transaction', 'b')
    c.sql('source', 'UPDATE cdc_test.b SET id=id+1 ORDER BY id DESC')
    same('every key moved by one', 'b')
    c.sql('source', 'UPDATE cdc_test.b SET id=id-1 ORDER BY id')
    same('and back', 'b')
    c.sql('source', 'USE cdc_test; INSERT INTO k SELECT seq,seq FROM seq_1_to_1000; START TRANSACTION; UPDATE b SET a=a+1; '
          'SAVEPOINT x; DELETE FROM b WHERE id%3=0; ROLLBACK TO x; DELETE FROM b WHERE id%5=0; COMMIT')
    same('changes with a savepoint and a cascade', 'b')
    c.check('the cascade', c.sql('target', 'SELECT COUNT(*),SUM(b) FROM cdc_test.k'), c.sql('source', 'SELECT COUNT(*),SUM(b) FROM cdc_test.k'))
    c.sql('source', 'USE cdc_test; CREATE TABLE n(id INT PRIMARY KEY, a INT, s VARCHAR(200))')
    c.sql('source', 'INSERT INTO cdc_test.n SELECT * FROM cdc_test.b')
    same('a copy into a new table', 'n')
    c.sql('source', "USE cdc_test; START TRANSACTION; DELETE FROM b; INSERT INTO n SELECT id+1000000,a,s FROM n WHERE id%2=0; ROLLBACK; "
          "START TRANSACTION; INSERT INTO n SELECT id+2000000,a,REPEAT('z',200) FROM n; DELETE FROM n WHERE id<2000000; COMMIT")
    same('one more', 'b', 'n')
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq+10000000,seq%1000,REPEAT('p',180) FROM seq_1_to_400000; "
          'INSERT INTO k SELECT seq,seq+10000000 FROM seq_1001_to_2000')
    same('parents again', 'b')
    c.sql('source', 'DELETE FROM cdc_test.b')
    same('one statement that deletes all parents', 'b')
    c.check('no child is left', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.k'), ['0'])
    c.sql('source', "USE cdc_test; INSERT INTO n SELECT seq+20000000,seq%1000,REPEAT('d',180) FROM seq_1_to_400000; "
          "ALTER TABLE n ADD COLUMN z INT; UPDATE n SET z=1 WHERE id%1000=0")
    same('a change of the table right after a big transaction', 'n')
    c.check('the new column', c.sql('target', 'SELECT COUNT(z),SUM(z) FROM cdc_test.n'),
            c.sql('source', 'SELECT COUNT(z),SUM(z) FROM cdc_test.n'))


def split():
    prepare()
    c.sql('target', 'SET GLOBAL duckdb_cdc_native_decode=OFF')
    c.sql('source', "USE cdc_test; INSERT INTO b SELECT seq,seq%1000,REPEAT(CHAR(65+seq%26),180) FROM seq_1_to_20000")
    same('a statement above max_allowed_packet of the target', 'b')
    c.sql('source', "UPDATE cdc_test.b SET a=a+1")
    same('an update above it', 'b')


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
    c.stop('target')
    leftover = c.ROOT / 'spool' / 'transaction-source-bin.000001-999999999'
    with open(leftover, 'wb') as out:
        out.truncate(2 << 40)
    c.start('target')
    c.sql('target', 'SET GLOBAL max_allowed_packet=1048576')
    c.enable()
    same('with a file that no record names', 'b')


SCENARIOS = {'big': big, 'split': split, 'wide_row': wide_row, 'kill': kill}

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
