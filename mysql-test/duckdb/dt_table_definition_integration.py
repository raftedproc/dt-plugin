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


SCENARIOS = {'names': names, 'special_names': special_names, 'database_name': database_name, 'table_list': table_list}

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
