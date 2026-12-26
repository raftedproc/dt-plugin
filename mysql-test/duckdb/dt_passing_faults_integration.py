import json
import socket
import subprocess
import sys
import threading
import time
import traceback
from contextlib import ExitStack

import cdc_plugin_integration as c


def until(name, condition, timeout=30):
    deadline = time.monotonic() + timeout
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError(name)
        time.sleep(0.05)


def connections():
    c.setup()
    c.enable()
    c.drain('initial drain')
    with ExitStack() as clients:
        held = [clients.enter_context(subprocess.Popen(c.client('source'), stdin=subprocess.PIPE,
                                                      stdout=subprocess.PIPE, text=True)) for _ in range(11)]

        def query(sql, client=held[0]):
            client.stdin.write(sql + ';\n')
            client.stdin.flush()
            return client.stdout.readline().strip()

        c.check('all source clients are ready', [query('SELECT 1', client) for client in held], ['1'] * 11)
        original = query('SELECT @@GLOBAL.max_connections')
        for limit, code in ((11, 1040), (10, 2002)):
            c.disable()
            until('eleven open source connections',
                  lambda: query("SELECT VARIABLE_VALUE FROM information_schema.GLOBAL_STATUS "
                                "WHERE VARIABLE_NAME='THREADS_CONNECTED'") == '11')
            c.check('set the connection limit', query(f'SET GLOBAL max_connections={limit}; '
                                                      'SELECT @@GLOBAL.max_connections'), str(limit))
            c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
            until(f'the source refuses the connection with {code}',
                  lambda: f'(error {code})' in c.status()['duckdb_cdc_error'])
            c.check('the stream waits', c.status()['duckdb_cdc_state'], 'CONNECTING')
            c.check('restore the connection limit',
                    query(f'INSERT INTO cdc_test.t VALUES({code},{limit}); SET GLOBAL max_connections={original}; '
                          'SELECT @@GLOBAL.max_connections'), original)
            c.drain(f'catch up after error {code}')
            c.check('the error is gone', c.status()['duckdb_cdc_error'], '')


class Proxy:
    def __init__(self, port):
        self.limit = None
        self.cuts = 0
        self.pairs = []
        self.port = port
        self.listener = socket.create_server(('127.0.0.1', port))
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            client = self.listener.accept()[0]
            server = socket.create_connection(('127.0.0.1', c.PORT_BASE))
            self.pairs.append((client, server))
            threading.Thread(target=self.copy, args=(client, server, None), daemon=True).start()
            threading.Thread(target=self.copy, args=(server, client, self.limit), daemon=True).start()

    def copy(self, source, target, limit):
        try:
            while limit is None or limit > 0:
                data = source.recv(65536 if limit is None else min(65536, limit))
                if not data:
                    break
                target.sendall(data)
                if limit is not None:
                    limit -= len(data)
            if limit == 0:
                self.cuts += 1
        except OSError:
            pass
        self.close((source, target))

    @staticmethod
    def close(pair):
        for end in pair:
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def cut(self):
        for pair in self.pairs:
            self.close(pair)
        self.pairs.clear()


def handshake():
    c.setup()
    proxy = Proxy(c.PORT_BASE + 2)
    c.stop('target')
    c.COMMANDS['target'] = [flag for flag in c.COMMANDS['target'] if not flag.startswith('--duckdb-cdc-source-port=')]
    c.COMMANDS['target'].append('--duckdb-cdc-source-port=' + str(proxy.port))
    c.start('target')
    c.enable()
    c.drain('through a proxy')
    for limit in (1, 50, 100, 200, 1000, 2000):
        proxy.limit = limit
        seen = proxy.cuts
        proxy.cut()
        until('a connection cut after ' + str(limit) + ' bytes', lambda: proxy.cuts > seen)
        c.status()
    proxy.limit = None
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('after connections cut during the handshake', timeout=60)
    c.disable()
    for limit in (200, 1000, 2000):
        c.stop('target')
        c.start('target')
        proxy.limit = limit
        seen = proxy.cuts
        c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
        until('the first connection cut after ' + str(limit) + ' bytes', lambda: proxy.cuts > seen + 1)
        c.check('the stream tries again', c.status()['duckdb_cdc_state'] != 'ERROR')
        proxy.limit = None
        c.sql('source', 'INSERT INTO cdc_test.t VALUES(' + str(100000 + limit) + ',1)')
        c.drain('after a first connection cut at ' + str(limit), timeout=60)
        c.disable()


def limits():
    c.setup()
    c.sql('source', 'SET SESSION sql_log_bin=0; USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY); '
          'CREATE TABLE k(id INT PRIMARY KEY, p INT, FOREIGN KEY(p) REFERENCES p(id) ON DELETE CASCADE); '
          'INSERT INTO p SELECT seq FROM seq_1_to_50; INSERT INTO k SELECT seq,seq FROM seq_1_to_50')
    c.sql('target', 'USE cdc_test; CREATE TABLE p(id INT PRIMARY KEY) ENGINE=DuckDB; '
          'CREATE TABLE k(id INT PRIMARY KEY, p INT) ENGINE=DuckDB; '
          'INSERT INTO p SELECT seq FROM seq_1_to_50; INSERT INTO k SELECT seq,seq FROM seq_1_to_50')
    for setting in ('max_statement_time=0.0001', 'sql_safe_updates=1', 'completion_type=2', 'max_join_size=1',
                    'sql_select_limit=1'):
        c.sql('target', 'SET GLOBAL ' + setting)
    free = ('SET SESSION max_statement_time=0, sql_big_selects=1, sql_select_limit=18446744073709551615; '
            "SELECT VARIABLE_VALUE FROM information_schema.GLOBAL_STATUS WHERE VARIABLE_NAME='Duckdb_cdc_")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.sql('source', 'USE cdc_test; DELETE FROM p WHERE id>10; ALTER TABLE t ADD COLUMN w INT DEFAULT 1; '
          'UPDATE t SET w=v; CREATE TABLE n(id INT PRIMARY KEY); INSERT INTO n VALUES(1)')
    until('limits of the target server', lambda: c.sql('target', free + "applied_position'") == c.source_head()[1:] or
          c.sql('target', free + "state'") == ['ERROR'])
    for setting in ('max_statement_time=0', 'sql_safe_updates=0', 'completion_type=0',
                    'max_join_size=18446744073709551615', 'sql_select_limit=18446744073709551615'):
        c.sql('target', 'SET GLOBAL ' + setting)
    c.drain('limits of the target server do not touch the transfer', ('t', 'u', 'p', 'k', 'n'))


def one_connection():
    c.setup()
    c.sql('source', "SET SESSION sql_log_bin=0; ALTER USER 'cdc'@'127.0.0.1' WITH MAX_USER_CONNECTIONS 1")
    c.sql('target', 'SET GLOBAL duckdb_cdc_enabled=ON')
    c.sql('source', 'INSERT INTO cdc_test.t VALUES(90,90)')
    c.drain('a first start with one allowed connection', timeout=60)
    c.wait_state('RUNNING')
    c.check('no error is left', c.status()['duckdb_cdc_error'], '')


SCENARIOS = {'connections': connections, 'one_connection': one_connection, 'handshake': handshake, 'limits': limits}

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
    (c.ROOT / ('dt-passing-faults-' + scenario + '-summary.json')).write_text(json.dumps(c.SUMMARY, indent=1))
    print(scenario, c.SUMMARY['status'], len(c.SUMMARY['checks']), 'checks')
    sys.exit(code)
