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


CHARSETS = ('latin1', 'latin1_bin', 'cp1251', 'koi8r', 'gbk', 'utf16', 'utf16le', 'ucs2', 'utf32')


def charsets():
    configured(['--max-allowed-packet=1M'])
    made = []
    for charset in CHARSETS:
        column = 'latin1 COLLATE latin1_bin' if charset == 'latin1_bin' else charset
        word = '\u00e9\u00fc' if charset.startswith('latin1') else '\u0416\u044f'
        for kind in ('VARCHAR(20)', 'CHAR(8)', 'TEXT', 'VARCHAR(300)'):
            name = charset + '_' + kind.split('(')[0].lower() + str(len(made))
            table(name, 'id INT PRIMARY KEY, v ' + kind + ' CHARACTER SET ' + column,
                  'id INT PRIMARY KEY, v ' + kind + ' CHARACTER SET utf8mb4')
            made.append((name, word))
    table('key_latin1', 'id VARCHAR(10) CHARACTER SET latin1 PRIMARY KEY, v INT', 'id VARCHAR(10) PRIMARY KEY, v INT')
    table('words', "id INT PRIMARY KEY, v ENUM('\u00e9','b') CHARACTER SET latin1, s SET('\u00e9','b') CHARACTER SET cp1250, "
          'b VARBINARY(9), n INT, t VARCHAR(9) CHARACTER SET cp1251',
          "id INT PRIMARY KEY, v ENUM('\u00e9','b'), s SET('\u00e9','b'), b VARBINARY(9), n INT, t VARCHAR(9)")
    enable()
    for name, word in made:
        changes(name, first="'" + word + "'", second="'z'")
        follows('text of ' + name, name)
    write("INSERT INTO cdc_test.key_latin1 VALUES('\u00e9',1),('b',2),('\u00fc',3); "
          "UPDATE cdc_test.key_latin1 SET v=9 WHERE id='\u00e9'; DELETE FROM cdc_test.key_latin1 WHERE id='\u00fc'")
    follows('a latin1 key', 'key_latin1')
    write("INSERT INTO cdc_test.words VALUES(1,'\u00e9','\u00e9,b',X'FFFE',5,'\u0416'),(2,'b','b',NULL,NULL,NULL),"
          "(3,NULL,'',X'00',0,''); UPDATE cdc_test.words SET v='b' WHERE id=1")
    follows('other columns next to converted text', 'words', 'id,v,s,HEX(b),n,t')
    write("USE cdc_test; BEGIN; INSERT INTO cdc_test.words(id,t) SELECT seq+10,REPEAT('\u0416',9) FROM seq_1_to_3000; "
          "UPDATE cdc_test.words SET t='\u044f' WHERE id>1500; COMMIT")
    follows('many converted rows', 'words', 'id,t')
    c.disable()
    enable()
    write("UPDATE cdc_test.words SET t='\u0436' WHERE id=11")
    follows('after a restart', 'words', 'id,t')


def large_text():
    configured(['--max-allowed-packet=1M'])
    table('p', 'id INT PRIMARY KEY, v VARCHAR(1000) CHARACTER SET latin1, w VARCHAR(20) CHARACTER SET utf16',
          'id INT PRIMARY KEY, v VARCHAR(1000), w VARCHAR(20)')
    table('k', 'id INT PRIMARY KEY, p INT, v VARCHAR(20) CHARACTER SET latin1, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE',
          'id INT PRIMARY KEY, p INT, v VARCHAR(20)')
    enable()
    write("USE cdc_test; INSERT INTO p VALUES(1,'\u00e9','\u0416'),(2,'b','b'); INSERT INTO k VALUES(1,1,'\u00fc'),(2,2,'\u00e9'); "
          "BEGIN; DELETE FROM p WHERE id=1; INSERT INTO k VALUES(3,2,'\u00e8'); COMMIT")
    follows('converted text next to a cascade', 'p')
    c.check('rows of the child', rows('target', 'k'), rows('source', 'k'))
    write("USE cdc_test; INSERT INTO p SELECT seq+10,REPEAT('\u00e9',1000),'\u0416\u044f' FROM seq_1_to_70000")
    deadline = time.monotonic() + 120
    while c.status().get('duckdb_cdc_applied_position') != c.source_head()[1] and time.monotonic() < deadline:
        time.sleep(0.5)
    follows('converted text in a large transaction', 'p', 'COUNT(*),SUM(CHAR_LENGTH(v)),SUM(CHAR_LENGTH(w)),MIN(v),MAX(w)')
    c.check('it had a file of its own', 'is kept in a file of its own' in c.log_text())


LATIN = 'id INT PRIMARY KEY, v VARCHAR(20) CHARACTER SET latin1'
PLAIN_TEXT = 'id INT PRIMARY KEY, v VARCHAR(20)'


def hold(on):
    c.sql('target', 'SET GLOBAL duckdb_cdc_apply_hold=' + ('ON' if on else 'OFF'))
    time.sleep(0.5)


def ascii_changed():
    c.setup()
    for name in ('r', 's'):
        table(name, LATIN, PLAIN_TEXT)
    time.sleep(1.2)
    write("INSERT INTO cdc_test.r VALUES(1,'abc')")
    time.sleep(1.2)
    write('CREATE INDEX first ON cdc_test.r(v)')
    write("INSERT INTO cdc_test.r VALUES(2,'def')")
    enable()
    follows('an index in the first backlog', 'r')
    write('USE cdc_test; ALTER TABLE r ADD COLUMN n INT; UPDATE r SET n=id; ALTER TABLE r ADD COLUMN m INT; UPDATE r SET m=id; '
          "CREATE INDEX later ON r(m); INSERT INTO r VALUES(3,'ghi',3,3)")
    follows('changes of the table in a live stream', 'r')
    write("SET TIMESTAMP=1600000000; INSERT INTO cdc_test.s VALUES(1,'abc')")
    follows('rows with a time in the past', 's')
    c.stop('target')
    write("INSERT INTO cdc_test.s VALUES(2,'abc')")
    time.sleep(1.2)
    write('ALTER TABLE cdc_test.s ADD COLUMN n INT')
    write("INSERT INTO cdc_test.s VALUES(3,'def',1)")
    c.start('target')
    enable()
    follows('a column added while the target was down', 's')
    for number, change in enumerate(('OPTIMIZE TABLE cdc_test.s', 'CREATE INDEX again ON cdc_test.s(v)',
                                     'ALTER TABLE cdc_test.s ADD COLUMN m INT', 'ALTER TABLE cdc_test.s DROP COLUMN m')):
        c.disable()
        write("INSERT INTO cdc_test.s(id,v) VALUES(" + str(10 + number) + ",'abc')")
        time.sleep(1.2)
        write(change)
        enable()
        follows('a backlog older than ' + change, 's')


def logged_charset():
    c.setup()
    c.sql('source', 'SET GLOBAL binlog_row_metadata=MINIMAL')
    table('r', 'id INT PRIMARY KEY, n INT, v VARCHAR(20) CHARACTER SET latin1, w CHAR(8) CHARACTER SET utf16, '
          "e ENUM('\u00e9','b') CHARACTER SET latin1, b VARBINARY(9), t TEXT CHARACTER SET cp1251",
          "id INT PRIMARY KEY, n INT, v VARCHAR(20), w CHAR(8), e ENUM('\u00e9','b'), b VARBINARY(9), t TEXT")
    time.sleep(1.2)
    write("INSERT INTO cdc_test.r VALUES(1,1,'\u00e9','\u0416','\u00e9',X'FF','\u044f')")
    time.sleep(1.2)
    write('CREATE INDEX i ON cdc_test.r(n)')
    enable()
    follows('rows that carry their character sets', 'r', 'id,n,v,w,e,HEX(b),t')


def unconvertible():
    c.setup()
    table('r', 'v VARCHAR(20) CHARACTER SET cp1251 COLLATE cp1251_bin PRIMARY KEY, n INT', 'v VARCHAR(20) PRIMARY KEY, n INT')
    enable()
    write("INSERT INTO cdc_test.r VALUES(_cp1251 X'98',1),('?',2)")
    refused('a byte that is no character', 'cdc_test.r', 'no equivalent')
    c.check('nothing of it arrived', rows('target', 'r'), [])


def cascade_key():
    c.setup()
    table('p', 'code VARCHAR(10) CHARACTER SET ascii PRIMARY KEY, note VARCHAR(50) CHARACTER SET latin1',
          'code VARCHAR(10) PRIMARY KEY, note VARCHAR(50)')
    table('k', 'id INT PRIMARY KEY, code VARCHAR(10) CHARACTER SET ascii, FOREIGN KEY(code) REFERENCES p(code) ON DELETE CASCADE',
          'id INT PRIMARY KEY, code VARCHAR(10)')
    enable()
    write("USE cdc_test; INSERT INTO p VALUES('a','\u00e9'),('b','y'); INSERT INTO k VALUES(1,'a'),(2,'b'); DELETE FROM p WHERE code='a'")
    follows('a cascade over an ASCII key', 'k')
    follows('its parent', 'p')


def mixed_key():
    c.setup()
    table('r', 'v VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin PRIMARY KEY, n INT', 'v VARCHAR(20) PRIMARY KEY, n INT')
    enable()
    hold(True)
    write("INSERT INTO cdc_test.r VALUES('a',1),('A',2),('\u00e9',3),('\u00c9',4),('e',5)")
    write("UPDATE cdc_test.r SET n=9 WHERE v='A'")
    write("DELETE FROM cdc_test.r WHERE v='\u00e9'; DELETE FROM cdc_test.r WHERE v='e'")
    hold(False)
    follows('converted and ASCII keys in one batch', 'r')


def indexed_while_waiting():
    c.setup()
    table('r', LATIN, PLAIN_TEXT)
    enable()
    write("INSERT INTO cdc_test.r VALUES(1,'\u00e9')")
    follows('a converted row', 'r')
    hold(True)
    for number, name in ((2, 'first'), (3, 'second')):
        write("INSERT INTO cdc_test.r VALUES(" + str(number) + ",'\u00e9')")
        time.sleep(1.2)
        write('CREATE INDEX ' + name + ' ON cdc_test.r(v)')
    hold(False)
    follows('converted rows that waited before an index', 'r')


def ascii_sets():
    c.setup()
    for charset in ('sjis', 'swe7'):
        table(charset, 'id INT PRIMARY KEY, v VARCHAR(20) CHARACTER SET ' + charset, PLAIN_TEXT)
    time.sleep(1.2)
    write("INSERT INTO cdc_test.sjis VALUES(1,'a ~1'); INSERT INTO cdc_test.swe7 VALUES(1,'abc 1')")
    time.sleep(1.2)
    write('CREATE INDEX i ON cdc_test.sjis(v); CREATE INDEX i ON cdc_test.swe7(v)')
    enable()
    follows('ASCII text that waited before an index', 'sjis')
    follows('letters of swe7', 'swe7')
    write("INSERT INTO cdc_test.swe7 VALUES(2,'\u00e9\u00c4')")
    follows('swe7 letters in place of punctuation', 'swe7')


def text_types():
    c.setup()
    table('a', 'id INT PRIMARY KEY, v TINYTEXT CHARACTER SET latin1', 'id INT PRIMARY KEY, v VARCHAR(255)')
    enable()
    write("INSERT INTO cdc_test.a VALUES(1,'abc')")
    follows('ASCII text of another type', 'a')
    write("INSERT INTO cdc_test.a VALUES(2,'\u00e9'),(3,'')")
    follows('converted text of another type', 'a')


def unique_source():
    c.setup()
    table('r', 'id INT, v INT', 'id INT PRIMARY KEY, v INT')
    enable()
    write('INSERT INTO cdc_test.r VALUES(1,1),(2,2); UPDATE cdc_test.r SET v=3 WHERE id=2; DELETE FROM cdc_test.r WHERE id=1')
    follows('a key that only the target has, over values that do not repeat', 'r')


def analyzed():
    c.setup()
    table('r', LATIN, PLAIN_TEXT)
    enable()
    for number in range(20):
        write('ANALYZE TABLE cdc_test.t; OPTIMIZE TABLE cdc_test.r; INSERT INTO cdc_test.r VALUES(' + str(number) + ",'z')")
    follows('rows between statements that change nothing', 'r')
    write("INSERT INTO cdc_test.r VALUES(50,'\u00e9')")
    follows('converted text after them', 'r')
    write("ALTER TABLE cdc_test.r ADD UNIQUE(id,v); INSERT INTO cdc_test.r VALUES(100,'z')")
    follows('rows after a new index', 'r')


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


def altered_later():
    c.setup()
    table('r', 'id INT PRIMARY KEY, v VARCHAR(20) CHARACTER SET latin1', 'id INT PRIMARY KEY, v VARCHAR(20)')
    time.sleep(1.1)
    write("INSERT INTO cdc_test.r VALUES(1,'\u00e9')")
    time.sleep(1.1)
    write('SET SESSION sql_log_bin=0; ALTER TABLE cdc_test.r MODIFY v VARCHAR(20) CHARACTER SET cp1250')
    c.enable()
    refused('rows older than the definition', 'cdc_test.r', 'changed on the source after these rows')
    c.check('nothing of it arrived', rows('target', 'r'), [])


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


def sequence():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE SEQUENCE cdc_test.numbers')
    enable()
    write('SELECT NEXTVAL(cdc_test.numbers); SELECT SETVAL(cdc_test.numbers,500000); BEGIN; '
          'INSERT INTO cdc_test.t VALUES(7,NEXTVAL(cdc_test.numbers)); COMMIT')
    follows('rows of a sequence are left out', 't')


def refusal(source, target, statements, *reasons, options=()):
    def scenario():
        configured(list(options))
        table('r', source, target)
        enable()
        write(statements)
        refused('refused', 'cdc_test.r', *reasons)
        c.check('nothing of it arrived', rows('target', 'r'), [])

    return scenario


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


def restarted_log():
    c.setup()
    c.sql('source', 'RESET MASTER')
    c.stop('target')
    c.SUMMARY.pop('initial_coordinates', None)
    head = c.source_head()
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target']
                            if not flag.startswith(('--duckdb-cdc-source-file=', '--duckdb-cdc-source-position='))]
    c.COMMANDS['target'] += ['--duckdb-cdc-source-file=' + head[0], '--duckdb-cdc-source-position=' + head[1]]
    c.SUMMARY['initial_coordinates'] = {'file': head[0], 'position': int(head[1])}
    c.start('target')
    enable()
    write('INSERT INTO cdc_test.t VALUES(4,4)')
    follows('a row before the restart of the log', 't')
    c.stop('target')
    c.stop('source')
    c.start('source')
    time.sleep(1.1)
    write('RESET MASTER; INSERT INTO cdc_test.t VALUES(5,5); INSERT INTO cdc_test.t VALUES(6,6)')
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    refused('the new log fits the old position', 'anew')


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
             'charsets': charsets, 'restarted_log': restarted_log, 'preserved': preserved, 'ascii_changed':
             ascii_changed, 'logged_charset': logged_charset, 'unconvertible': unconvertible, 'cascade_key':
             cascade_key, 'text_types': text_types, 'unique_source': unique_source, 'analyzed': analyzed,
             'slow_definition': slow_definition, 'same_second': same_second, 'altered_unchecked': altered_unchecked, 'mixed_key': mixed_key, 'ascii_sets': ascii_sets, 'indexed_while_waiting': indexed_while_waiting, 'large_text': large_text, 'sequence': sequence, 'altered_later':
             altered_later, 'definition_unreadable': definition_unreadable, 'source_down': source_down,
             'without_privilege': without_privilege, **REFUSALS}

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
