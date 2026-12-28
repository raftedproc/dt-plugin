import json
import subprocess
import sys
import time
import traceback

import cdc_plugin_integration as c

NAMED = ("SELECT TABLE_NAME,COLUMN_NAME,COLUMN_TYPE,COLUMN_KEY FROM information_schema.COLUMNS "
         "WHERE TABLE_SCHEMA='cdc_test' AND TABLE_NAME IN ('n','m') ORDER BY 1,ORDINAL_POSITION")


def names():
    c.setup()
    c.enable()
    c.sql('source', 'SET NAMES utf8mb4; USE cdc_test; CREATE TABLE n(`\u2116` INT, `\u0418\u043c\u044f` VARCHAR(9), `a.b/c#d` INT, id INT, '
          'PRIMARY KEY(`\u2116`), KEY `k.\u0438`(`a.b/c#d`)); '
          "INSERT INTO n VALUES(1,'a',1,1),(2,'b',2,2); ALTER TABLE n ADD COLUMN `\u0446\u0435\u043d\u0430 #1` DECIMAL(5,2) DEFAULT 1.5; "
          "INSERT INTO n VALUES(3,'c',3,3,3); UPDATE n SET `\u0418\u043c\u044f`='d',`a.b/c#d`=9 WHERE `\u2116`=1; "
          'ALTER TABLE n DROP COLUMN `a.b/c#d`; DELETE FROM n WHERE `\u2116`=2; '
          'ALTER TABLE n ADD COLUMN \u0433\u043e\u0440\u043e\u0434 CHAR(5); UPDATE n SET \u0433\u043e\u0440\u043e\u0434=\'x\' WHERE id=3')
    c.drain('columns with names outside ASCII', ('t', 'n'))
    named = 'SET NAMES utf8mb4; ' + NAMED
    c.check('their definitions', c.sql('target', named), c.sql('source', named))
    c.check('the names arrived', '\u0418\u043c\u044f' in ' '.join(c.sql('target', named)))
    result = c.run(c.client('source') + ['--default-character-set=latin1', '-e', 'CREATE TABLE cdc_test.m(id INT PRIMARY KEY, `\u00e9` INT)'])
    c.check('a client without UTF-8', result.returncode, 0)
    values = c.wait_state('ERROR', allow_error=True)
    c.check('it is refused with a reason', 'did not use UTF-8' in values['duckdb_cdc_error'])


UTF8 = 'SET NAMES utf8mb4; '
BOTH = (('source', 'InnoDB'), ('target', 'DuckDB'))


def bt(name):
    return '`' + name.replace('`', '``') + '`'


def table(name, source, target=None, database='cdc_test'):
    for node, engine in BOTH:
        definition = source if node == 'source' or target is None else target
        body = definition + ')'
        tail = ''
        if definition.endswith(' -- ('):
            body, tail = definition[:-5].rsplit(')', 1)
            body += ')'
        c.sql(node, UTF8 + ('SET SESSION sql_log_bin=0; ' if node == 'source' else '') +
              'CREATE TABLE ' + bt(database) + '.' + bt(name) + '(' + body + ' ENGINE=' + engine + tail)


def rows(node, name, columns='*', database='cdc_test'):
    return c.sql(node, UTF8 + 'SELECT ' + columns + ' FROM ' + bt(database) + '.' + bt(name) + ' ORDER BY 1')


def enable():
    time.sleep(1.1)
    c.enable()


def follows(label, name, columns='*', database='cdc_test'):
    deadline = time.monotonic() + 20
    while True:
        values = c.status()
        head = c.source_head()
        if [values.get('duckdb_cdc_applied_file'), values.get('duckdb_cdc_applied_position')] == head:
            break
        if time.monotonic() > deadline:
            raise TimeoutError(label + ': ' + repr(values))
        time.sleep(0.1)
    c.check(label, rows('target', name, columns, database), rows('source', name, columns, database))


def write(sql):
    c.sql('source', UTF8 + sql)


def refused(label, *reasons):
    error = c.wait_state('ERROR', allow_error=True)['duckdb_cdc_error']
    c.check(label + ': ' + error, all(reason in error for reason in reasons))


def configured(options):
    start = c.start

    def changed(node, extra=None):
        if node == 'target' and extra is not None:
            keys = [option.split('=')[0] for option in options]
            extra = [item for item in extra if item.split('=')[0] not in keys and
                     not (item.startswith('--duckdb-cdc-database=') and '--duckdb-cdc-include-tables' in keys)]
            extra += options
        start(node, extra)

    c.start = changed
    c.setup()


def changes(name, database='cdc_test', first="'a'", second="'b'"):
    target = bt(database) + '.' + bt(name)
    write('INSERT INTO ' + target + ' VALUES(1,' + first + '),(2,' + second + '),(3,' + first + '),(4,NULL); '
          'UPDATE ' + target + ' SET v=' + second + ' WHERE id=1; DELETE FROM ' + target + ' WHERE id=3')


def special_names():
    c.setup()
    odd = ('\u0417\u0430\u043a\u0430\u0437\u044b', 'a b-c', 'x.y', 'q`t', '\u0434' * 64, 'n#1', 's\\l')
    for name in odd:
        table(name, 'id INT PRIMARY KEY, v VARCHAR(20)')
    enable()
    for name in odd:
        changes(name, first="'\u00e9'")
        follows('rows of ' + name, name)


def database_name():
    database = '\u043c\u0430\u0433\u0430\u0437\u0438\u043d-1'
    configured(['--duckdb-cdc-database=' + database])
    for node, _ in BOTH:
        c.sql(node, UTF8 + ('SET SESSION sql_log_bin=0; ' if node == 'source' else '') + 'CREATE DATABASE ' + bt(database))
    table('t', 'id INT PRIMARY KEY, v VARCHAR(20)', database=database)
    enable()
    changes('t', database)
    follows('a database with a name outside ASCII', 't', database=database)


def table_list():
    database, name = 'my-shop', '\u0417\u0430\u043a\u0430\u0437\u044b'
    configured(['--duckdb-cdc-include-tables=' + database + '.' + name + ',' + database + '.order-items'])
    for node, _ in BOTH:
        c.sql(node, ('SET SESSION sql_log_bin=0; ' if node == 'source' else '') + 'CREATE DATABASE ' + bt(database))
    for each in (name, 'order-items', 'other'):
        table(each, 'id INT PRIMARY KEY, v VARCHAR(20)', database=database)
    enable()
    for each in (name, 'order-items'):
        changes(each, database)
        follows('a listed table ' + each, each, database=database)
    changes('other', database)
    follows('a table outside the list', 'order-items', database=database)
    c.check('is left alone', rows('target', 'other', database=database), [])


def unique_source():
    c.setup()
    table('r', 'id INT, v INT', 'id INT PRIMARY KEY, v INT')
    enable()
    write('INSERT INTO cdc_test.r VALUES(1,1),(2,2); UPDATE cdc_test.r SET v=3 WHERE id=2; DELETE FROM cdc_test.r WHERE id=1')
    follows('a key that only the target has, over values that do not repeat', 'r')


def slow_definition():
    c.setup()
    table('r', PLAIN_TEXT)
    enable()
    slow = subprocess.Popen(c.client('source') + ['-e', 'SET sql_log_bin=0; CREATE TABLE cdc_test.big AS SELECT SLEEP(45) a'])
    time.sleep(1)
    write("INSERT INTO cdc_test.r VALUES(1,'a')")
    started = time.monotonic()
    while rows('target', 'r') != ['1\ta'] and time.monotonic() - started < 70:
        time.sleep(0.5)
    c.check('a slow answer about other tables is not waited for forever', rows('target', 'r'), ['1\ta'])
    slow.wait(60)


def same_second():
    c.setup()
    table('r', 'id INT PRIMARY KEY, a INT, b INT', 'id INT PRIMARY KEY, b INT, a INT')
    created = c.sql('source', "SELECT UNIX_TIMESTAMP(CREATE_TIME) FROM information_schema.TABLES WHERE TABLE_SCHEMA='cdc_test' "
                    "AND TABLE_NAME='r'")[0]
    enable()
    write('SET TIMESTAMP=' + created + '; INSERT INTO cdc_test.r VALUES(1,1,5)')
    refused('rows of the second of the CREATE', 'cdc_test.r', 'another order')
    c.check('nothing of it arrived', rows('target', 'r'), [])


def altered_unchecked():
    c.setup()
    table('r', 'id INT PRIMARY KEY, a INT, b INT', 'id INT PRIMARY KEY, b INT, a INT')
    enable()
    write('ALTER TABLE cdc_test.r ADD COLUMN c INT')
    changed = c.sql('source', "SELECT UNIX_TIMESTAMP(CREATE_TIME) FROM information_schema.TABLES WHERE TABLE_SCHEMA='cdc_test' "
                    "AND TABLE_NAME='r'")[0]
    write('SET TIMESTAMP=' + changed + '; INSERT INTO cdc_test.r VALUES(1,1,5,7)')
    refused('an ALTER does not hide another order of columns', 'cdc_test.r', 'another order')
    c.check('nothing of it arrived', rows('target', 'r'), [])


def preserved():
    configured(['--duckdb-cdc-cascades=OFF'])
    c.sql('source', "REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'")
    table('unseen', 'id INT PRIMARY KEY, v VARCHAR(20)')
    enable()
    changes('unseen')
    follows('an account that sees no definitions', 'unseen')
    c.disable()
    c.sql('source', "GRANT REFERENCES ON *.* TO 'cdc'@'127.0.0.1'")
    table('renamed', 'id INT PRIMARY KEY, a VARCHAR(9)', 'other INT PRIMARY KEY, b VARCHAR(9)')
    table('more', 'id INT PRIMARY KEY, v VARCHAR(9)', 'id INT PRIMARY KEY, v VARCHAR(9), w INT DEFAULT 7')
    table('computed', 'id INT PRIMARY KEY, v INT, g INT AS (v*2) STORED, h INT AS (v+1) VIRTUAL',
          'id INT PRIMARY KEY, v INT, g INT, h INT')
    table('hashed', 'id INT PRIMARY KEY, v TEXT, UNIQUE(v)', 'id INT PRIMARY KEY, v TEXT')
    table('wider', 'a INT, b INT, v INT, PRIMARY KEY(a), UNIQUE(b)', 'a INT, b INT, v INT, PRIMARY KEY(b,a)')
    enable()
    write("INSERT INTO cdc_test.hashed VALUES(1,'a'),(2,'b'); UPDATE cdc_test.hashed SET v='c' WHERE id=1")
    write("INSERT INTO cdc_test.renamed VALUES(1,'a'),(2,'b'); UPDATE cdc_test.renamed SET a='c' WHERE id=1; "
          'DELETE FROM cdc_test.renamed WHERE id=2')
    write("INSERT INTO cdc_test.more VALUES(1,'a'),(2,'b'); INSERT INTO cdc_test.computed(id,v) VALUES(1,1),(2,2); "
          'UPDATE cdc_test.computed SET v=9 WHERE id=1; INSERT INTO cdc_test.wider VALUES(1,1,1),(2,2,2); '
          'DELETE FROM cdc_test.wider WHERE a=1')
    c.check('renamed target column', c.status()['duckdb_cdc_state'], 'RUNNING')
    follows('rows go by position', 'renamed')
    follows('an extra column of the target', 'more', 'id,v')
    follows('generated columns into ordinary ones', 'computed')
    follows('a long unique key of the source', 'hashed')
    follows('a wider key on the target', 'wider')


def definition_unreadable():
    c.setup()
    enable()
    time.sleep(2)
    c.sql('source', "SET SESSION sql_log_bin=0; ALTER USER 'cdc'@'127.0.0.1' IDENTIFIED BY 'another password'")
    write('INSERT INTO cdc_test.t VALUES(60,60); UPDATE cdc_test.t SET v=61 WHERE id=1')
    follows('the definition cannot be asked for', 't')


def source_down():
    c.setup()
    enable()
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=ON')
    time.sleep(1)
    write('INSERT INTO cdc_test.t VALUES(60,60); UPDATE cdc_test.t SET v=61 WHERE id=1')
    wanted = rows('source', 't')
    before = rows('target', 't')
    time.sleep(5)
    c.stop('source')
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=OFF')
    time.sleep(20)
    values = c.status(allow_error=True)
    c.check('a source that is down is no error', values['duckdb_cdc_state'] != 'ERROR')
    c.check('the rows wait for the definition', rows('target', 't'), before)
    c.start('source')
    deadline = time.monotonic() + 30
    while rows('target', 't') != wanted and time.monotonic() < deadline:
        time.sleep(0.2)
    follows('the source is back', 't')
    c.check('every waiting row arrived', rows('target', 't'), wanted)


def without_privilege():
    configured(['--duckdb-cdc-cascades=OFF'])
    c.sql('source', "SET SESSION sql_log_bin=0; REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'")
    enable()
    write('INSERT INTO cdc_test.t VALUES(60,60); UPDATE cdc_test.t SET v=61 WHERE id=1')
    follows('an account that sees no definition', 't')
    logged = ''.join(path.read_text(errors='replace') for path in c.ROOT.glob('*.err'))
    c.check('the missing checks are reported', 'the definition of cdc_test.t could not be read on the source' in logged)


def refusal(source, target, statements, *reasons, options=()):
    def scenario():
        configured(list(options))
        table('r', source, target)
        enable()
        write(statements)
        refused('refused', 'cdc_test.r', *reasons)
        c.check('nothing of it arrived', rows('target', 'r'), [])

    return scenario


TWO = 'INSERT INTO cdc_test.r VALUES(1,1,5),(2,2,6)'
PLAIN = 'id INT PRIMARY KEY, a INT, b INT'
REFUSALS = {
    'fewer_columns': refusal(PLAIN, 'id INT PRIMARY KEY, a INT', TWO, 'values would be lost'),
    'middle_column': refusal(PLAIN, 'id INT PRIMARY KEY, b INT', TWO, 'values would be lost'),
    'column_order': refusal(PLAIN, 'id INT PRIMARY KEY, b INT, a INT', TWO, 'another order'),
    'narrower_key': refusal('a INT, b INT, v INT, PRIMARY KEY(a,b)', 'a INT, b INT, v INT, PRIMARY KEY(a)',
                            'INSERT INTO cdc_test.r VALUES(1,1,1),(1,2,2)', 'not unique on the source'),
    'versioned': refusal('id INT PRIMARY KEY, v INT) WITH SYSTEM VERSIONING -- (', 'id INT PRIMARY KEY, v INT',
                         'INSERT INTO cdc_test.r VALUES(1,1)', 'SYSTEM VERSIONING'),
    'versioned_columns': refusal('id INT PRIMARY KEY, v INT, s TIMESTAMP(6) AS ROW START, e TIMESTAMP(6) AS ROW END, '
                                 'PERIOD FOR SYSTEM_TIME(s,e)) WITH SYSTEM VERSIONING -- (',
                                 'id INT PRIMARY KEY, v INT, s TIMESTAMP(6) NULL, e TIMESTAMP(6) NULL',
                                 'INSERT INTO cdc_test.r(id,v) VALUES(1,1)', 'SYSTEM VERSIONING'),
    'compressed': refusal('id INT PRIMARY KEY, v TEXT COMPRESSED', 'id INT PRIMARY KEY, v TEXT',
                          "INSERT INTO cdc_test.r VALUES(1,REPEAT('a',500))", 'COMPRESSED'),
    'without_key': refusal('id INT, v INT', 'id INT, v INT', 'INSERT INTO cdc_test.r VALUES(1,1)',
                           'requires a primary key', options=['--duckdb-require-primary-key=OFF']),
}


SCENARIOS = {'names': names, 'special_names': special_names, 'database_name': database_name, 'table_list': table_list,
              'unique_source': unique_source, 'slow_definition': slow_definition, 'same_second': same_second, 'altered_unchecked': altered_unchecked, 'preserved': preserved, 'definition_unreadable': definition_unreadable, 'source_down': source_down, 'without_privilege': without_privilege, **REFUSALS}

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
    (c.ROOT / ('dt-table-definition-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
