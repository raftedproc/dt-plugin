import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback

import cdc_plugin_integration as c

TABLES = {
    'orders': ('id INT UNSIGNED PRIMARY KEY, code VARCHAR(16) NOT NULL, total INT', 'UNIQUE KEY(code)'),
    'items': ('id INT PRIMARY KEY, order_id INT UNSIGNED, price INT',
              'FOREIGN KEY(order_id) REFERENCES orders(id) ON DELETE CASCADE ON UPDATE CASCADE'),
    'invoices': ('id BIGINT PRIMARY KEY, order_id INT UNSIGNED',
                 'FOREIGN KEY(order_id) REFERENCES orders(id) ON DELETE CASCADE ON UPDATE CASCADE'),
    'invoice_lines': ('id INT PRIMARY KEY, invoice_id BIGINT, price INT',
                      'FOREIGN KEY(invoice_id) REFERENCES invoices(id) ON DELETE CASCADE'),
    'notes': ('id INT PRIMARY KEY, order_id INT UNSIGNED, body VARCHAR(20)',
              'FOREIGN KEY(order_id) REFERENCES orders(id) ON DELETE SET NULL ON UPDATE CASCADE'),
    'labels': ('id INT PRIMARY KEY, code VARCHAR(16)',
               'FOREIGN KEY(code) REFERENCES orders(code) ON DELETE CASCADE'),
    'tree': ('id INT PRIMARY KEY, parent_id INT', 'FOREIGN KEY(parent_id) REFERENCES tree(id) ON DELETE CASCADE'),
    'timed': ('id INT PRIMARY KEY, order_id INT UNSIGNED, '
              "changed TIMESTAMP NOT NULL DEFAULT '2020-01-01 00:00:00' ON UPDATE CURRENT_TIMESTAMP",
              'FOREIGN KEY(order_id) REFERENCES orders(id) ON DELETE SET NULL ON UPDATE CASCADE'),
    'looped': ('id INT PRIMARY KEY, order_id INT UNSIGNED, parent_id INT',
               'FOREIGN KEY(order_id) REFERENCES orders(id) ON DELETE CASCADE, '
               'FOREIGN KEY(parent_id) REFERENCES looped(id) ON DELETE CASCADE'),
    'pairs': ('a INT, b SMALLINT, v INT, PRIMARY KEY(a, b)', ''),
    'pair_items': ('id INT PRIMARY KEY, a INT, b SMALLINT',
                   'FOREIGN KEY(a, b) REFERENCES pairs(a, b) ON DELETE CASCADE'),
}
c.ORDER_BY['pairs'] = 'a, b'


def names():
    return ('t', 'u') + tuple(TABLES)


def create(source_grant=True, target_text=''):
    c.setup()
    source, target = [], []
    for name, (columns, constraint) in TABLES.items():
        source.append('CREATE TABLE cdc_test.' + name + '(' + columns + (', ' + constraint if constraint else '') +
                      ') ENGINE=InnoDB')
        target.append('CREATE TABLE cdc_test.' + name + '(' + columns.replace('code VARCHAR(16)', 'code VARCHAR(16)' + target_text) + ') ENGINE=DuckDB')
    c.sql('source', 'SET SESSION sql_log_bin=0; USE cdc_test; ' + '; '.join(source))
    c.sql('target', 'USE cdc_test; ' + '; '.join(target))
    if not source_grant:
        c.sql('source', "SET SESSION sql_log_bin=0; REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'")


def seed(first, count=6):
    for start in range(first + 100, first + count, 100):
        seed(start, min(100, first + count - start))
    rows = range(first, first + min(count, 100))
    c.sql('source', 'USE cdc_test; START TRANSACTION; ' + '; '.join(
        f"INSERT INTO orders VALUES({i}, 'Code{i}', {i}); "
        f'INSERT INTO items VALUES({i * 10}, {i}, 5), ({i * 10 + 1}, {i}, 7); '
        f'INSERT INTO invoices VALUES({i * 100}, {i}); '
        f'INSERT INTO invoice_lines VALUES({i * 100}, {i * 100}, 1), ({i * 100 + 1}, {i * 100}, 2); '
        f"INSERT INTO notes VALUES({i}, {i}, 'n'); "
        f"INSERT INTO labels VALUES({i}, 'Code{i}')" for i in rows) + '; COMMIT')


def step(name, statements):
    c.sql('source', 'USE cdc_test; ' + statements)
    c.drain(name, names())


def cascade():
    create()
    seed(1, 9)
    c.enable()
    c.drain('rows before any delete', names())
    c.check('the state of a new stream', c.status()['duckdb_cdc_cascades'], 'COMPLETE')
    c.check('the log names the repeated keys', 'foreign keys with cascades are repeated' in c.log_text())
    step('delete one parent', 'DELETE FROM orders WHERE id=1')
    c.check('the source removed the children', c.sql('source', 'SELECT COUNT(*) FROM cdc_test.items WHERE order_id=1'),
            ['0'])
    step('a set of parents', 'DELETE FROM orders WHERE id IN (2, 3)')
    step('replace keeps the parent and drops its children', "REPLACE INTO orders VALUES(4, 'Code4', 44)")
    step('update of the parent key', 'UPDATE notes SET order_id=NULL; UPDATE orders SET id=4000000000 WHERE id=5')
    c.check('the child follows the new key', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE '
                                                 'order_id=4000000000'), ['2'])
    step('update that keeps the key', 'UPDATE orders SET total=total+1')
    step('delete and insert again in one transaction',
         "START TRANSACTION; DELETE FROM orders WHERE id=6; INSERT INTO orders VALUES(6, 'Code6', 1); "
         "INSERT INTO items VALUES(60, 6, 9); COMMIT")
    step('rolled back delete', "START TRANSACTION; DELETE FROM orders WHERE id=7; ROLLBACK; "
         "UPDATE orders SET total=0 WHERE id=7")
    step('foreign_key_checks=0 leaves the children',
         'SET SESSION foreign_key_checks=0; DELETE FROM orders WHERE id=7')
    c.check('the orphan rows stay on both sides', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE '
                                                       'order_id=7'), ['2'])
    step('a tree of one table', 'INSERT INTO tree VALUES(1, NULL), (2, 1), (3, 2), (4, 3), (5, NULL), (6, 5); '
         'DELETE FROM tree WHERE id=1')
    c.check('only the other tree is left', c.sql('target', 'SELECT id FROM cdc_test.tree ORDER BY id'), ['5', '6'])
    step('a tree deleted child first', 'DELETE FROM tree ORDER BY id DESC')
    step('a composite key', 'INSERT INTO pairs VALUES(1, -1, 0), (1, 2, 0); '
         'INSERT INTO pair_items VALUES(1, 1, -1), (2, 1, 2), (3, NULL, 2); DELETE FROM pairs WHERE b=-1')
    step('automatic times stay as on the source', "INSERT INTO orders VALUES(700, 'a700', 1), (701, 'a701', 1); "
         'INSERT INTO timed(id, order_id) VALUES(1, 700), (2, 701); DELETE FROM orders WHERE id=700; '
         'UPDATE orders SET id=702 WHERE id=701')
    c.check('the time was not touched', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.timed WHERE '
                                             "changed='2020-01-01 00:00:00'"), ['2'])
    step('a row that references itself', "INSERT INTO orders VALUES(710, 'a710', 1); "
         'INSERT INTO looped VALUES(1, 710, 1), (2, NULL, 1), (3, NULL, 3); DELETE FROM orders WHERE id=710')
    c.check('only the unrelated loop is left', c.sql('target', 'SELECT id FROM cdc_test.looped'), ['3'])
    step('a dropped parent replaced by a table with another column order', 'SET SESSION foreign_key_checks=0; '
         'CREATE TABLE pairs_new(v INT NOT NULL, b SMALLINT NOT NULL, a INT NOT NULL, PRIMARY KEY(a, b)) ENGINE=InnoDB; '
         'INSERT INTO pairs_new VALUES(2, 2, 1), (0, 7, 7); DROP TABLE pairs; RENAME TABLE pairs_new TO pairs; '
         'SET SESSION foreign_key_checks=1; DELETE FROM pairs WHERE a=1')
    c.check('the child row went with it', c.sql('target', 'SELECT id FROM cdc_test.pair_items'), ['3'])
    step('a text key in another letter case', "UPDATE labels SET code='CODE8' WHERE id=8; DELETE FROM orders WHERE id=8")
    c.check('the label is gone', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.labels WHERE id=8'), ['0'])
    seed(1000, 500)
    step('many parents in one statement', 'DELETE FROM orders WHERE id BETWEEN 1000 AND 1499')
    seed(2000, 40)
    c.sql('source', 'USE cdc_test; ' + '; '.join(
        f'UPDATE t SET v=v+1 WHERE id=1; DELETE FROM orders WHERE id={i}' for i in range(2000, 2030)))
    c.drain('deletes mixed with other changes', names())
    c.disable()
    c.stop('target')
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=2030')
    c.start('target')
    c.sql('source', "SET SESSION sql_log_bin=0; REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'")
    c.enable()
    c.drain('a restart uses the stored definition', names())
    c.check('the state after a restart', c.status()['duckdb_cdc_cascades'], 'COMPLETE')
    step('a renamed child', 'RENAME TABLE items TO items_new; DELETE FROM orders WHERE id=2031; '
         'RENAME TABLE items_new TO items')
    step('a renamed parent', 'RENAME TABLE orders TO orders_new; DELETE FROM orders_new WHERE id=2032; '
         'RENAME TABLE orders_new TO orders')
    step('a new parent column', 'ALTER TABLE orders ADD COLUMN extra INT; DELETE FROM orders WHERE id=2033')
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON *.* TO 'cdc'@'127.0.0.1'")
    step('a dropped child', 'DROP TABLE invoice_lines; CREATE TABLE invoice_lines(id INT PRIMARY KEY, '
         'invoice_id BIGINT, price INT) ENGINE=InnoDB; INSERT INTO invoice_lines VALUES(1, 203400, 1); '
         'DELETE FROM orders WHERE id=2034')
    c.check('a table without the key keeps its row', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.invoice_lines '
                                                          'WHERE id=1'), ['1'])


def crash():
    create()
    seed(1, 200)
    c.enable()
    c.drain('rows before the crash', names())
    c.sql('source', 'USE cdc_test; ' + '; '.join(f'DELETE FROM orders WHERE id={i}' for i in range(1, 150)))
    time.sleep(0.4)
    c.SERVERS['target'].kill()
    c.SERVERS['target'].wait(timeout=10)
    c.start('target')
    c.enable()
    c.drain('the cascades continue after SIGKILL', names())


def grants():
    create(source_grant=False)
    before = c.snapshot('target', names())
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.sql('source', "INSERT INTO cdc_test.orders VALUES(1, 'a', 1)")
    values = c.wait_state('ERROR', allow_error=True)
    c.check('the error names the missing privilege', 'REFERENCES' in values['duckdb_cdc_error'])
    c.check('nothing was applied', c.snapshot('target', names()), before)
    c.disable()
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'")
    c.enable()
    c.drain('the stream continues after the grant', names())
    seed(2, 2)
    step('cascade after the grant', 'DELETE FROM orders WHERE id=2')


def selectonly():
    create(source_grant=False)
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT SELECT ON *.* TO 'cdc'@'127.0.0.1'")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.sql('source', "INSERT INTO cdc_test.orders VALUES(1, 'a', 1)")
    values = c.wait_state('ERROR', allow_error=True)
    c.check('SELECT alone does not show the keys', 'REFERENCES' in values['duckdb_cdc_error'])
    c.disable()
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'")
    c.enable()
    seed(2, 2)
    step('cascade after the grant', 'DELETE FROM orders WHERE id=2')


def middlegrant():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE DATABASE other; '
          'CREATE TABLE cdc_test.region(id INT PRIMARY KEY) ENGINE=InnoDB; '
          'CREATE TABLE other.accounts(id INT PRIMARY KEY, region INT, '
          'FOREIGN KEY(region) REFERENCES cdc_test.region(id) ON DELETE CASCADE) ENGINE=InnoDB; '
          'CREATE TABLE cdc_test.bills(id INT PRIMARY KEY, account INT, '
          'FOREIGN KEY(account) REFERENCES other.accounts(id) ON DELETE CASCADE) ENGINE=InnoDB; '
          "REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'; GRANT SELECT ON *.* TO 'cdc'@'127.0.0.1'; "
          "GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'")
    c.sql('target', 'CREATE TABLE cdc_test.region(id INT PRIMARY KEY) ENGINE=DuckDB; '
          'CREATE TABLE cdc_test.bills(id INT PRIMARY KEY, account INT) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a hidden table between two transferred ones is named', 'other.accounts' in values['duckdb_cdc_error'] and
            'REFERENCES ON `other`' in values['duckdb_cdc_error'])


def renamedgrant():
    create(source_grant=False)
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT SELECT ON cdc_test.* TO 'cdc'@'127.0.0.1'; " + '; '.join(
        f"GRANT REFERENCES ON cdc_test.{name} TO 'cdc'@'127.0.0.1'" for name in names()))
    seed(1, 2)
    c.sql('source', 'RENAME TABLE cdc_test.items TO cdc_test.items2')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a renamed table without the privilege is named', 'cdc_test.items2' in values['duckdb_cdc_error'])


def hiddenrename():
    create(source_grant=False)
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + '; '.join(
        f"GRANT REFERENCES ON cdc_test.{name} TO 'cdc'@'127.0.0.1'" for name in names()))
    seed(1, 2)
    c.sql('source', 'RENAME TABLE cdc_test.items TO cdc_test.items2')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('privileges on single tables are not enough', 'cdc_test.*' in values['duckdb_cdc_error'])
    c.disable()
    c.sql('source', "SET SESSION sql_log_bin=0; CREATE ROLE viewer; GRANT REFERENCES ON cdc_test.* TO viewer; "
          "GRANT viewer TO 'cdc'@'127.0.0.1'; SET DEFAULT ROLE viewer FOR 'cdc'@'127.0.0.1'")
    c.sql('target', 'CREATE TABLE cdc_test.only_here(id INT PRIMARY KEY) ENGINE=DuckDB')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('with a role the rename itself is refused: ' + values['duckdb_cdc_error'], 'foreign keys were read' in values['duckdb_cdc_error'])


def denied():
    create(source_grant=False)
    if int(c.sql('source', 'SELECT VERSION()')[0].split('.')[0]) < 13:
        print('DENY needs MariaDB 13')
        return
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'; "
          "DENY REFERENCES ON cdc_test.items TO 'cdc'@'127.0.0.1'")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a table hidden by DENY is named', 'cdc_test.items' in values['duckdb_cdc_error'])


def deniedcolumn():
    create(source_grant=False)
    if int(c.sql('source', 'SELECT VERSION()')[0].split('.')[0]) < 13:
        print('DENY needs MariaDB 13')
        return
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'; "
          "DENY REFERENCES (id) ON cdc_test.items TO 'cdc'@'127.0.0.1'")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a table hidden by DENY on a column is named', 'cdc_test.items' in values['duckdb_cdc_error'])


def lettercase():
    create()
    for node in ('source', 'target'):
        c.check(node + ' folds names', c.sql(node, 'SELECT @@lower_case_table_names'), ['1'])
    seed(1, 9)
    c.enable()
    step('a delete with folded names', 'DELETE FROM orders WHERE id=1')
    step('a parent altered in capitals', 'ALTER TABLE ORDERS ADD COLUMN extra INT; DELETE FROM orders WHERE id=2')
    step('a parent renamed in capitals', 'RENAME TABLE orders TO ORDERS_X; DELETE FROM orders_x WHERE id=3; '
         'RENAME TABLE Orders_x TO Orders; DELETE FROM orders WHERE id=4')
    step('a child renamed in capitals', 'RENAME TABLE Items TO ITEMS_X; DELETE FROM orders WHERE id=5; '
         'RENAME TABLE items_x TO Items; UPDATE ORDERS SET id=60 WHERE id=6')


def dropped():
    create(source_grant=False)
    c.sql('source', "SET SESSION sql_log_bin=0; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'")
    c.sql('target', 'CREATE TABLE cdc_test.only_here(id INT PRIMARY KEY) ENGINE=DuckDB')
    seed(1, 4)
    c.sql('source', 'USE cdc_test; DROP TABLE pair_items; DROP TABLE u; DELETE FROM orders WHERE id=1; '
          'RENAME TABLE t TO t2; RENAME TABLE t2 TO t3; CREATE TABLE t2(id INT PRIMARY KEY) ENGINE=InnoDB; DROP TABLE t2')
    c.enable()
    left = [name for name in names() if name not in ('t', 'u', 'pair_items')] + ['t3']
    c.drain('tables dropped and renamed on the source before the first start', left)
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=2; RENAME TABLE cdc_test.t3 TO cdc_test.t4; '
          'INSERT INTO cdc_test.t4 VALUES(90,90)')
    c.drain('changes after the foreign keys were read', left[:-1] + ['t4'])


def adopt():
    create()
    copies(('orders',))
    seed(1, 6)
    c.stop('target')
    c.COMMANDS['target'] += ['--duckdb-cdc-cascades=OFF']
    c.start('target')
    c.enable()
    c.drain('rows before the swap', names())
    held = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    held.stdin.write('LOCK TABLES _duckdb_cdc.checkpoints WRITE; SELECT 1;\n')
    held.stdin.flush()
    held.stdout.readline()
    c.sql('source', 'USE cdc_test; ' + swap_sql('orders'))
    deadline = time.monotonic() + 15
    while c.sql('target', 'SELECT done FROM _duckdb_cdc.ddl_recovery') != ['1']:
        if time.monotonic() > deadline:
            raise AssertionError('the swap was not journaled')
        time.sleep(0.05)
    c.SERVERS['target'].kill()
    c.SERVERS['target'].wait(timeout=10)
    held.kill()
    held.wait()
    c.COMMANDS['target'].remove('--duckdb-cdc-cascades=OFF')
    c.start('target')
    c.enable()
    c.sql('source', 'USE cdc_test; DELETE FROM orders_new WHERE id=1; '
          "INSERT INTO orders VALUES(2, 'x', 0); DELETE FROM orders WHERE id=2")
    c.drain('keys read after an unfinished swap', names() + ('orders_new',))
    c.check('the children followed the right parent', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE '
                                                           'order_id IN (1, 2)'), ['2'])


def columngrant():
    c.setup()
    c.sql('source', "SET SESSION sql_log_bin=0; CREATE DATABASE other; CREATE TABLE other.p(id INT PRIMARY KEY); "
          "CREATE TABLE other.k(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES other.p(id) ON DELETE CASCADE); "
          "REVOKE REFERENCES ON *.* FROM 'cdc'@'127.0.0.1'; GRANT REFERENCES ON cdc_test.* TO 'cdc'@'127.0.0.1'; "
          "GRANT REFERENCES(id) ON other.k TO 'cdc'@'127.0.0.1'")
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('a foreign key of another database that the account sees in part')


def schema_packet():
    c.setup()
    before = c.snapshot('target')
    columns = ', '.join(f'c{j} INT' for j in range(200))
    tables = [f'wide{i}' for i in range(10)]
    c.sql('source', 'USE cdc_test; UPDATE t SET v=v+1 WHERE id=1; ' + '; '.join(
        f'CREATE TABLE {table}(id INT PRIMARY KEY, {columns})' for table in tables))
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    error = c.wait_state('ERROR', allow_error=True)['duckdb_cdc_error']
    size = re.search(r'schema metadata needs a (\d+) byte statement', error)
    c.check('schema error identifies the limit and remedy',
            size is not None and int(size[1]) >= 16384 and 'max_allowed_packet is 16384 bytes' in error and '128M' in error)
    initial = c.SUMMARY['initial_coordinates']
    c.check('checkpoint still at the snapshot', c.sql('target', 'SELECT file,position FROM _duckdb_cdc.checkpoints'),
            [initial['file'] + '\t' + str(initial['position'])])
    c.check('queued changes have not been applied', c.snapshot('target'), before)
    c.check('no partial schema saved', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.foreign_keys'), ['0'])
    c.check('no partial layouts saved', c.sql('target', 'SELECT COUNT(*) FROM _duckdb_cdc.source_columns'), ['0'])
    c.disable()
    c.sql('source', 'USE cdc_test; INSERT INTO wide9(id,c199) VALUES(1,42); DELETE FROM u WHERE id=2')
    c.sql('target', 'SET GLOBAL max_allowed_packet=134217728')
    c.enable()
    c.drain('queued changes after raising the limit', ['t', 'u'] + tables)
    c.disable()
    c.stop('target')
    c.COMMANDS['target'] += ['--max-allowed-packet=128M']
    c.start('target')
    c.sql('source', 'UPDATE cdc_test.wide9 SET c199=c199+1 WHERE id=1')
    c.enable()
    c.drain('saved schema and position after restart', ['t', 'u'] + tables)


def growing():
    c.setup()
    c.sql('target', 'SET GLOBAL max_allowed_packet=134217728')
    c.sql('source', 'SET SESSION sql_log_bin=0; USE cdc_test; ' + '; '.join(
        f'CREATE TABLE wide{i}(id INT PRIMARY KEY, ' + ', '.join(f'c{j} INT' for j in range(200)) + ')'
        for i in range(60)))
    count = 150
    writer = threading.Thread(target=c.sql, args=('source', 'USE cdc_test; ' + '; '.join(
        f'CREATE TABLE new{i}(id INT PRIMARY KEY, v INT)' for i in range(count))))
    writer.start()
    c.enable()
    writer.join()
    c.sql('source', f'INSERT INTO cdc_test.new{count - 1} VALUES(1,1); INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('tables created while the foreign keys are read', ['t'] + [f'new{i}' for i in range(count)], timeout=120)


def turkish():
    TABLES['orders'] = (TABLES['orders'][0].replace('VARCHAR(16)', 'VARCHAR(16) COLLATE utf8mb4_turkish_ci'),
                        TABLES['orders'][1])
    TABLES['labels'] = (TABLES['labels'][0].replace('VARCHAR(16)', 'VARCHAR(16) COLLATE utf8mb4_turkish_ci'),
                        TABLES['labels'][1])
    create()
    c.enable()
    c.sql('source', "USE cdc_test; INSERT INTO orders VALUES(1, 'I1', 0), (2, 'i1', 0); "
          "INSERT INTO labels VALUES(1, 'I1'), (2, 'i1')")
    c.drain('codes that differ only for this collation', names())
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=1')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a language collation is refused', 'collation' in values['duckdb_cdc_error'])
    c.check('no label was removed', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.labels'), ['2'])


def backlog():
    create()
    copies(('orders',))
    seed(1, 4)
    before = c.snapshot('target', names())
    c.sql('source', 'USE cdc_test; DELETE FROM orders WHERE id=1; ALTER TABLE invoices ADD COLUMN extra INT; '
          'DELETE FROM orders WHERE id=2')
    c.enable()
    c.drain('a parent altered before the first start', names())
    c.disable()
    c.sql('target', 'DELETE FROM _duckdb_cdc.foreign_keys')
    c.sql('source', 'USE cdc_test; ' + swap_sql('orders') + '; DELETE FROM orders_new WHERE id=3')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a swap older than the stored keys is refused', 'before its foreign keys were read' in
            values['duckdb_cdc_error'])
    c.check('the children of the later delete stay', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE '
                                                          'order_id=3'), ['2'])
    c.disable()
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('it stays refused after a restart', 'before its foreign keys were read' in values['duckdb_cdc_error'])


def collation():
    create(target_text=' COLLATE utf8mb4_bin')
    seed(1, 3)
    c.enable()
    c.drain('rows with another collation on the target', names())
    c.sql('source', "UPDATE cdc_test.labels SET code='CODE2' WHERE id=2; DELETE FROM cdc_test.orders WHERE id=2")
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a key that compares differently on the target is refused', 'collation' in values['duckdb_cdc_error'])


def triggers():
    create()
    c.sql('source', 'SET SESSION sql_log_bin=0; CREATE TRIGGER cdc_test.gone AFTER DELETE ON cdc_test.orders '
          'FOR EACH ROW INSERT INTO cdc_test.pairs VALUES(OLD.id, 0, 0)')
    c.stop('target')
    c.COMMANDS['target'] += ['--max-allowed-packet=67108864']
    c.start('target')
    c.sql('source', "USE cdc_test; INSERT INTO orders SELECT seq, CONCAT('c', seq), 0 FROM seq_1_to_6000")
    c.sql('source', 'USE cdc_test; INSERT INTO items SELECT seq, seq, 0 FROM seq_1_to_100')
    c.enable()
    c.drain('rows before the big delete', names(), timeout=120)
    c.sql('source', 'DELETE FROM cdc_test.orders')
    c.drain('a big delete with a trigger that writes a row for each', names(), timeout=300)
    peak = [line for line in open(f"/proc/{c.SERVERS['target'].pid}/status") if line.startswith('VmHWM')]
    c.SUMMARY['peak'] = peak
    c.check('memory stays bounded', int(peak[0].split()[1]) < 1500 * 1024)


def filtered(excluded):
    create()
    seed(1, 4)
    selected = [name for name in names() if name not in excluded]
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'] += ['--duckdb-cdc-include-tables=' + ','.join('cdc_test.' + name for name in selected)]
    c.start('target')
    c.enable()
    c.drain('selected rows', selected)
    return selected


def parent():
    selected = filtered(('orders',))
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=1')
    c.drain('the parent table is not transferred', selected)
    c.sql('source', 'UPDATE cdc_test.t SET v=v+1; DELETE FROM cdc_test.orders WHERE id=2; UPDATE cdc_test.u SET v=v+1')
    c.drain('mixed with selected changes', selected)
    c.sql('source', 'RENAME TABLE cdc_test.orders TO cdc_test.sales; DELETE FROM cdc_test.sales WHERE id=3')
    c.drain('the parent was renamed', selected)
    c.sql('source', 'ALTER TABLE cdc_test.sales ADD COLUMN extra INT FIRST')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a change of the parent columns is refused', 'sales is not transferred' in values['duckdb_cdc_error'])


def followed_parent():
    filtered(('orders',))
    c.sql('source', "USE cdc_test; ALTER TABLE orders ADD note VARCHAR(9) DEFAULT 'q'; DELETE FROM orders WHERE id=1; ALTER TABLE orders ADD COLUMN IF NOT EXISTS id INT; "
          "DELETE FROM orders WHERE id=2")
    selected = [name for name in names() if name != 'orders']
    c.drain('a parent outside the allowlist gets a column', selected)
    c.sql('source', 'USE cdc_test; ALTER TABLE orders ADD first_one INT FIRST; DELETE FROM orders WHERE id=3')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('its key moves to another place', 'its columns changed' in values['duckdb_cdc_error'])


def moved_parent():
    filtered(('orders',))
    c.disable()
    c.sql('source', 'USE cdc_test; ALTER TABLE orders ADD x INT DEFAULT 3 FIRST; DELETE FROM orders WHERE id=1; ALTER TABLE orders DROP x')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a key that moved and came back', 'columns of cdc_test.orders differ' in values['duckdb_cdc_error'])


def many():
    c.setup()
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE m(id INT PRIMARY KEY); CREATE TABLE c1(id INT PRIMARY KEY, m INT, FOREIGN KEY(m) REFERENCES m(id) ON DELETE CASCADE); '
          'CREATE TABLE c2(id INT PRIMARY KEY, c INT, FOREIGN KEY(c) REFERENCES c1(id) ON DELETE CASCADE); '
          'INSERT INTO m SELECT seq FROM seq_1_to_50; INSERT INTO c1 SELECT seq,1+seq%50 FROM seq_1_to_500; INSERT INTO c2 SELECT seq,seq FROM seq_1_to_500')
    c.drain('parents and children', ('m', 'c1', 'c2'))
    c.sql('source', 'USE cdc_test; DELETE FROM m WHERE id=1; INSERT INTO m VALUES(1); INSERT INTO c1 VALUES(1001,1); INSERT INTO c2 VALUES(1001,1001); '
          'DELETE FROM m WHERE id=2; DELETE FROM c1 WHERE m=3; DELETE FROM m WHERE id=3; DELETE FROM m WHERE id=4; BEGIN; DELETE FROM m WHERE id=5; '
          'INSERT INTO m VALUES(5); INSERT INTO c1 VALUES(1005,5); DELETE FROM m WHERE id=5; COMMIT; DELETE FROM m WHERE id=1; UPDATE c1 SET m=7 WHERE m=8; '
          'DELETE FROM m WHERE id=8; DELETE FROM m WHERE id=7; ' + '; '.join(f'DELETE FROM m WHERE id={i}' for i in range(20, 45)))
    c.drain('single deletes next to changes of the children', ('m', 'c1', 'c2'))


def bytes_key():
    c.setup()
    c.enable()
    c.sql('source', "USE cdc_test; CREATE TABLE b(id BINARY(16) PRIMARY KEY, n INT); CREATE TABLE bk(id INT PRIMARY KEY, b BINARY(16), "
          "FOREIGN KEY(b) REFERENCES b(id) ON DELETE CASCADE ON UPDATE CASCADE); INSERT INTO b VALUES(x'00112233445566778899AABBCCDDEE00',1),(x'01',2),(x'0203',3); "
          "INSERT INTO bk VALUES(1,x'00112233445566778899AABBCCDDEE00'),(2,x'01'),(3,x'0203'),(4,NULL); DELETE FROM b WHERE n=1; UPDATE b SET id=x'0500' WHERE n=2; "
          "DELETE FROM b WHERE n=3; CREATE TABLE vb(id VARBINARY(20) PRIMARY KEY); CREATE TABLE vk(id INT PRIMARY KEY, b VARBINARY(20), "
          "FOREIGN KEY(b) REFERENCES vb(id) ON DELETE CASCADE); INSERT INTO vb VALUES(x'41'),(x'4100'); INSERT INTO vk VALUES(1,x'41'),(2,x'4100'); DELETE FROM vb WHERE id=x'41'")
    c.drain('keys of bytes', ('t', 'vk'))
    for table in ('b', 'bk', 'vb'):
        rows = f'SELECT HEX({"id" if table != "bk" else "b"}) FROM cdc_test.{table} ORDER BY 1'
        c.check('rows of ' + table, c.sql('target', rows), c.sql('source', rows))


def switched_off():
    c.setup()
    c.stop('target')
    c.COMMANDS['target'] += ['--max-allowed-packet=67108864']
    c.start('target')
    c.enable()
    c.sql('source', 'USE cdc_test; CREATE TABLE m(id INT PRIMARY KEY); ' + '; '.join(
        f'CREATE TABLE d{i}(id INT PRIMARY KEY, m INT, FOREIGN KEY(m) REFERENCES m(id) ON DELETE CASCADE)' for i in range(4)) +
          '; INSERT INTO m SELECT seq FROM seq_1_to_100000; ' + '; '.join(f'INSERT INTO d{i} SELECT seq,seq FROM seq_1_to_100000' for i in range(4)))
    c.drain('many children', ('t',), timeout=120)
    c.sql('source', 'DELETE FROM cdc_test.m')
    deadline = time.monotonic() + 60
    while c.status()['duckdb_cdc_apply_stage'] != 'APPLYING' and time.monotonic() < deadline:
        time.sleep(0.05)
    started = time.monotonic()
    c.disable()
    c.check('OFF in the middle of a cascade', time.monotonic() - started < 20)
    c.enable()
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(500,500)')
    c.drain('the cascade is repeated', ('t', 'm', 'd0', 'd3'), timeout=200)


def middle():
    selected = filtered(('invoices',))
    rows = c.snapshot('target', selected)
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=1')
    values = c.wait_state('ERROR', allow_error=True)
    c.check('a cascade through a missing table is refused', 'not transferred' in values['duckdb_cdc_error'])
    c.check('nothing of the transaction was applied', c.snapshot('target', selected), rows)


def off():
    create()
    seed(1, 2)
    c.stop('target')
    c.COMMANDS['target'] += ['--duckdb-cdc-cascades=OFF']
    c.start('target')
    c.enable()
    c.drain('rows before the delete', names())
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=1')
    c.drain('the parent row is deleted', ('t', 'u', 'orders'))
    c.check('without the repeat the child rows stay', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE '
                                                            'order_id=1'), ['2'])
    c.check('the log warns about it', 'duckdb_cdc_cascades is OFF' in c.log_text())
    c.check('the state without the repeat', c.status()['duckdb_cdc_cascades'], 'OFF')
    c.disable()
    c.stop('target')
    c.COMMANDS['target'].remove('--duckdb-cdc-cascades=OFF')
    c.start('target')
    c.enable()
    c.sql('source', 'DELETE FROM cdc_test.orders WHERE id=2')
    c.drain('the repeat is on again', ('t', 'u', 'orders'))
    c.check('new cascades are repeated', c.sql('target', 'SELECT COUNT(*) FROM cdc_test.items WHERE order_id=2'), ['0'])
    c.check('the state remembers the gap', c.status()['duckdb_cdc_cascades'], 'PARTIAL')


def copies(tables):
    source, target = [], []
    for name in tables:
        columns, constraint = TABLES[name]
        source.append(f'CREATE TABLE cdc_test.{name}_new({columns}' + (', ' + constraint.replace(
            'REFERENCES ', 'REFERENCES cdc_test.') if constraint else '') + ') ENGINE=InnoDB')
        target.append(f'CREATE TABLE cdc_test.{name}_new({columns}) ENGINE=DuckDB')
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + '; '.join(source))
    c.sql('target', '; '.join(target))


def swap_sql(name):
    return f'RENAME TABLE {name} TO {name}_old, {name}_new TO {name}, {name}_old TO {name}_new'


def swap():
    create()
    copies(('orders', 'items'))
    seed(1, 12)
    c.sql('source', "USE cdc_test; INSERT INTO orders_new SELECT id, CONCAT(code, 'x'), total FROM orders; "
          'INSERT INTO items_new SELECT id + 1000, order_id, 9 FROM items')
    c.enable()
    every = names() + ('orders_new', 'items_new')

    def both(name, statements):
        c.sql('source', 'USE cdc_test; ' + statements)
        c.drain(name, every)

    both('rows before the swap', 'DELETE FROM orders WHERE id=1')
    both('the child table is swapped', swap_sql('items') + '; DELETE FROM orders WHERE id=2')
    both('the parent table is swapped', swap_sql('orders') + '; DELETE FROM orders WHERE id=3; '
         'DELETE FROM orders_new WHERE id=4')
    both('parent and child are swapped together', swap_sql('orders') + ', ' + swap_sql('items')[len('RENAME TABLE '):] +
         '; DELETE FROM orders WHERE id=5; DELETE FROM orders_new WHERE id=6')
    c.sql('source', 'USE cdc_test; ' + '; '.join(
        swap_sql('orders') + f'; DELETE FROM orders WHERE id={i}; DELETE FROM orders_new WHERE id={i}'
        for i in range(7, 12)))
    time.sleep(0.3)
    c.SERVERS['target'].kill()
    c.SERVERS['target'].wait(timeout=10)
    c.start('target')
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    try:
        c.wait_state('RUNNING')
        c.drain('swaps and cascades after SIGKILL', every)
    except RuntimeError as error:
        if 'DDL catalog mismatch' not in str(error):
            raise
        c.SUMMARY['stopped_by_catalog_mismatch'] = True
        unfinished = c.sql('target', 'SELECT done,ddl FROM _duckdb_cdc.ddl_recovery')
        c.check('only an unfinished rename may stop the stream',
                [row.split('`')[0] for row in unfinished], ['0\tRENAME TABLE '])
        return
    c.check('the state after the swaps', c.status()['duckdb_cdc_cascades'], 'COMPLETE')


def swapparent():
    create()
    copies(('orders',))
    seed(1, 12)
    selected = [name for name in names() if name != 'orders']
    c.sql('target', 'DROP TABLE cdc_test.orders; DROP TABLE cdc_test.orders_new')
    c.sql('source', "INSERT INTO cdc_test.orders_new SELECT id, CONCAT(code, 'x'), total FROM cdc_test.orders")
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-database=')]
    c.COMMANDS['target'] += ['--duckdb-cdc-include-tables=' + ','.join(
        'cdc_test.' + name for name in selected + ['u_new'])]
    c.start('target')
    c.enable()
    step_tables = selected
    c.drain('selected rows', step_tables)
    held = subprocess.Popen(c.client('target'), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    held.stdin.write('LOCK TABLES _duckdb_cdc.checkpoints WRITE; SELECT 1;\n')
    held.stdin.flush()
    held.stdout.readline()
    c.sql('source', 'USE cdc_test; ' + swap_sql('orders') + ', u TO u_new; '
          'DELETE FROM orders WHERE id=1; DELETE FROM orders_new WHERE id=2; RENAME TABLE u_new TO u')
    deadline = time.monotonic() + 15
    while c.sql('target', 'SELECT done FROM _duckdb_cdc.ddl_recovery') != ['1']:
        if time.monotonic() > deadline:
            raise AssertionError('the rename was not journaled')
        time.sleep(0.05)
    c.SERVERS['target'].kill()
    c.SERVERS['target'].wait(timeout=10)
    held.kill()
    held.wait()
    c.start('target')
    c.enable()
    c.drain('a swap of excluded parents survives SIGKILL next to a selected rename', step_tables)


def compaction():
    c.setup()
    parent, child = 'id INT PRIMARY KEY, n INT', 'id INT PRIMARY KEY, a INT, b INT, v INT'
    c.sql('source', f'SET SESSION sql_log_bin=0; USE cdc_test; CREATE TABLE p({parent}); CREATE TABLE k({child}, '
          'FOREIGN KEY(a) REFERENCES p(id) ON DELETE SET NULL, FOREIGN KEY(b) REFERENCES p(id) ON UPDATE CASCADE)')
    c.sql('target', f'USE cdc_test; CREATE TABLE p({parent}) ENGINE=DuckDB; CREATE TABLE k({child}) ENGINE=DuckDB')
    rows = ('USE cdc_test; INSERT INTO p SELECT seq,0 FROM seq_1_to_2000; '
            'INSERT INTO k SELECT seq,1+seq%1000,1001+seq%1000,0 FROM seq_1_to_40000')
    c.sql('source', 'SET SESSION sql_log_bin=0; ' + rows)
    c.sql('target', rows)
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-apply-')]
    c.COMMANDS['target'] += ['--duckdb-cdc-checkpoint-wal-bytes=300000', '--duckdb-cdc-checkpoint-max-interval-ms=300',
                             '--duckdb-cdc-vacuum-every=2', '--duckdb-cdc-vacuum-swap=ON', '--duckdb-cdc-vacuum-online=ON',
                             '--duckdb-cdc-vacuum-min-dead-percent=0', '--duckdb-cdc-vacuum-copy-rows-per-sec=8000', '--max-allowed-packet=16M']
    c.start('target')
    c.enable()

    def compacted(name, change):
        def finished():
            values = c.status()
            return int(values['duckdb_cdc_compactions']) + int(values['duckdb_cdc_compaction_failures'])

        deadline, count, done, before = time.monotonic() + 120, 0, False, 0
        while not done or finished() == before:
            if time.monotonic() > deadline:
                raise TimeoutError('no compaction: ' + name)
            count += 1
            c.sql('source', f'UPDATE cdc_test.k SET v=v+1 WHERE id%50={count % 50}')
            if not done and c.status()['duckdb_cdc_compaction_phase'] == '2':
                before = finished()
                time.sleep(0.5)
                c.sql('source', 'USE cdc_test; ' + change)
                done = True
            time.sleep(0.1)
        c.drain(name, ('t', 'p', 'k'), timeout=60)

    compacted('SET NULL while the table is compacted', 'DELETE FROM p WHERE id BETWEEN 10 AND 60')
    compacted('ON UPDATE CASCADE while the table is compacted', 'UPDATE p SET id=id+100000 WHERE id BETWEEN 1010 AND 1060')
    before = int(c.status()['duckdb_cdc_compactions'])
    deadline = time.monotonic() + 120
    while int(c.status()['duckdb_cdc_compactions']) == before:
        if time.monotonic() > deadline:
            raise TimeoutError('no compaction after a cascade')
        c.sql('source', 'UPDATE cdc_test.k SET v=v+1 WHERE id%50=7')
        time.sleep(0.1)
    c.drain('a compaction without cascades still ends', ('t', 'p', 'k'), timeout=60)


SCENARIOS = {'compaction': compaction, 'growing': growing, 'schema_packet': schema_packet, 'columngrant': columngrant, 'cascade': cascade, 'swap': swap, 'swapparent': swapparent, 'off': off, 'parent': parent, 'followed_parent': followed_parent, 'moved_parent': moved_parent, 'many': many, 'bytes_key': bytes_key, 'switched_off': switched_off, 'middle': middle, 'crash': crash, 'grants': grants,
             'selectonly': selectonly, 'middlegrant': middlegrant, 'turkish': turkish, 'renamedgrant': renamedgrant,
             'hiddenrename': hiddenrename, 'lettercase': lettercase, 'dropped': dropped, 'denied': denied,
             'deniedcolumn': deniedcolumn, 'adopt': adopt, 'backlog': backlog, 'collation': collation, 'triggers': triggers}

if __name__ == '__main__':
    if len(sys.argv) == 1:
        folded = dict(os.environ, CDC_TEST_SOURCE_CASE_MODE='1', CDC_TEST_TARGET_CASE_MODE='1')
        codes = [subprocess.run([sys.executable, '-B', __file__, name],
                                env=folded if name == 'lettercase' else None).returncode for name in SCENARIOS]
        sys.exit(1 if any(codes) else 0)
    scenario = sys.argv[1]
    code = 0
    try:
        SCENARIOS[scenario]()
        for node in ('target', 'source'):
            c.stop(node)
        c.SUMMARY['status'] = 'passed'
    except Exception as error:
        c.SUMMARY['status'] = 'failed'
        c.SUMMARY['error'] = traceback.format_exc()
        print(traceback.format_exc(), file=sys.stderr)
        code = 1
    finally:
        for proc in c.SERVERS.values():
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    (c.ROOT / ('dt-foreign-key-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
