import configparser
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


MODULE_PATH = Path(__file__).resolve().parents[2] / 'cdc' / 'bootstrap.py'
SPEC = importlib.util.spec_from_file_location('cdc_bootstrap_under_test', MODULE_PATH)
bootstrap = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bootstrap)


class TemporaryTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)


class MetadataTest(TemporaryTest):
    def parse(self, content, names=('items',)):
        path = self.root / 'metadata'
        path.write_text(content)
        return bootstrap.metadata(path, 'app', names)

    def test_source_and_master_coordinates_with_zero_rows(self):
        for section, file_key, position_key in (('source', 'source_log_file', 'source_log_pos'),
                                                ('master', 'File', 'Position')):
            for quoted in (False, True):
                with self.subTest(section=section, quoted=quoted):
                    filename = 'source-bin.000001'
                    position = '4'
                    if quoted:
                        filename, position = '"' + filename + '"', '"' + position + '"'
                    content = ('[' + section + ']\n' + file_key + '=' + filename + '\n' +
                               position_key + '=' + position + '\n[`app`.`items`]\nrows=0\n' +
                               '[`app`.`other`]\nrows=123\n')
                    self.assertEqual(self.parse(content, ('items', 'other')),
                                     ({'file': 'source-bin.000001', 'position': 4},
                                      {'items': 0, 'other': 123}))

    def test_invalid_or_missing_coordinates(self):
        for coordinates in ('', 'File=source-bin.000001\n', 'Position=4\n',
                            'File=../source-bin\nPosition=4\n',
                            'File=source-bin\nPosition=3\n',
                            'File=source-bin\nPosition=-4\n',
                            'File=source-bin\nPosition=4.5\n',
                            'File=source-bin\nPosition=abc\n'):
            with self.subTest(coordinates=coordinates):
                with self.assertRaisesRegex(RuntimeError, 'binlog coordinates'):
                    self.parse('[master]\n' + coordinates + '[`app`.`items`]\nrows=0\n')
        with self.assertRaises((KeyError, RuntimeError, configparser.Error)):
            self.parse('[`app`.`items`]\nrows=0\n')

    def test_missing_or_invalid_table_counts(self):
        prefix = '[master]\nFile=source-bin\nPosition=4\n'
        for table in ('', '[`other`.`items`]\nrows=1\n', '[`app`.`items`]\n',
                      '[`app`.`items`]\nrows=-1\n', '[`app`.`items`]\nrows=1.5\n',
                      '[`app`.`items`]\nrows=unknown\n'):
            with self.subTest(table=table):
                with self.assertRaisesRegex(RuntimeError, 'metadata|row count'):
                    self.parse(prefix + table)

    def test_duplicate_sections_and_keys_are_rejected(self):
        content = '[master]\nFile=source-bin\nPosition=4\n[`app`.`items`]\nrows=0\n'
        for extra in ('[master]\nFile=other-bin\nPosition=5\n',
                      '[`app`.`items`]\nrows=1\n', 'rows=1\n'):
            with self.subTest(extra=extra):
                with self.assertRaises(configparser.Error):
                    self.parse(content + extra)

    def test_release_metadata_repeats_config_section(self):
        content = ('[config]\nquote-character=BACKTICK\n[source]\nSOURCE_LOG_FILE="bin.000001"\n'
                   'SOURCE_LOG_POS=123\n[`app`.`items`]\nrows=2\n[config]\nmax-statement-size=1024\n')
        self.assertEqual(self.parse(content), ({'file': 'bin.000001', 'position': 123}, {'items': 2}))

    def test_ambiguous_source_and_master_sections_are_rejected(self):
        content = ('[source]\nsource_log_file=new-bin\nsource_log_pos=8\n'
                   '[master]\nFile=old-bin\nPosition=4\n[`app`.`items`]\nrows=0\n')
        with self.assertRaises((RuntimeError, configparser.Error)):
            self.parse(content)


class SchemaTest(unittest.TestCase):
    def transform(self, sql):
        return bootstrap.transform_schema(sql, 'app', 'items')

    def test_changes_only_real_engine_option(self):
        sql = r'''CREATE TABLE `items` (
  `id` int PRIMARY KEY,
  `value` varchar(255) DEFAULT 'ENGINE=InnoDB; it\'s ''quoted'' text',
  `other` varchar(255) DEFAULT "ENGINE=InnoDB; \"escaped\" ""doubled""",
  `engine` varchar(30) COMMENT 'ENGINE=InnoDB; UNIQUE FOREIGN GENERATED'
) /* ENGINE=InnoDB; */ ENGINE /* ENGINE=InnoDB; */ = InnoDB
COMMENT='ENGINE=InnoDB; unchanged';'''
        expected = sql.replace('= InnoDB\n', '= DuckDB\n')
        self.assertEqual(self.transform(sql), expected)

    def test_qualified_table_and_set_statements(self):
        ddl = 'CREATE TABLE IF NOT EXISTS `app`.`items` (`id` int PRIMARY KEY) ENGINE=InnoDB;'
        self.assertEqual(self.transform("SET NAMES utf8mb4;\n" + ddl + '\nSET time_zone="+00:00";'),
                         ddl.replace('ENGINE=InnoDB', 'ENGINE=DuckDB'))
        self.assertEqual(self.transform('CREATE TABLE app.items (id int) engine=innodb;'),
                         'CREATE TABLE app.items (id int) engine=DuckDB;')

    def test_line_comments_and_semicolons_do_not_split_create(self):
        sql = ('CREATE TABLE items (id int,\n-- ENGINE=InnoDB;\n'
               "value varchar(32) DEFAULT 'a;b'\n# ENGINE=InnoDB;\n) ENGINE=InnoDB;")
        self.assertEqual(self.transform(sql), sql[:-len('InnoDB;')] + 'DuckDB;')

    def test_table_database_or_engine_mismatch(self):
        for sql, message in (
                ('CREATE TABLE other (id int) ENGINE=InnoDB;', 'table mismatch'),
                ('CREATE TABLE other.items (id int) ENGINE=InnoDB;', 'database mismatch'),
                ('CREATE TABLE items (id int) ENGINE=MyISAM;', 'Expected ENGINE=InnoDB')):
            with self.subTest(sql=sql):
                with self.assertRaisesRegex(RuntimeError, message):
                    self.transform(sql)

    def test_missing_duplicate_engine_and_extra_statements(self):
        ddl = 'CREATE TABLE items (id int) ENGINE=InnoDB;'
        for sql in ('CREATE TABLE items (id int);',
                    'CREATE TABLE items (id int) ENGINE=InnoDB ENGINE=InnoDB;',
                    ddl + ddl, 'DROP TABLE items;' + ddl, ddl + 'DROP TABLE items;',
                    'SET NAMES utf8mb4;'):
            with self.subTest(sql=sql):
                with self.assertRaises(RuntimeError):
                    self.transform(sql)

    def test_unsupported_schema_constructs(self):
        for body, suffix in (
                ('id int, UNIQUE KEY uq (id)', ''),
                ('id int, FOREIGN KEY (id) REFERENCES parent(id)', ''),
                ('id int, derived int GENERATED ALWAYS AS (id + 1) STORED', ''),
                ('id int', ' PARTITION BY HASH(id) PARTITIONS 2'),
                ('id int', ' /*!50100 PARTITION BY HASH(id) PARTITIONS 2 */'),
                ('id int /*!80000 INVISIBLE */', ''),
                ('id int /*M!100301 INVISIBLE */', ''),
                ('id int, CHECK (id > 0)', ''),
                ('id int', ' WITH SYSTEM VERSIONING')):
            sql = 'CREATE TABLE items (' + body + ') ENGINE=InnoDB' + suffix + ';'
            with self.subTest(sql=sql):
                with self.assertRaisesRegex(RuntimeError, 'Unsupported|Executable comments'):
                    self.transform(sql)


class ConnectionTest(TemporaryTest):
    def connection(self, content, mode=0o600):
        path = self.root / 'connection.cnf'
        path.write_text(content)
        path.chmod(mode)
        return bootstrap.read_connection(path)

    def test_private_socket_config_and_tcp_tls(self):
        self.assertEqual(self.connection('[client]\nuser=operator\nsocket=/tmp/db.sock\n'),
                         {'user': 'operator', 'socket': '/tmp/db.sock'})
        values = self.connection('[client]\nuser=operator\nhost=db.example\nssl-ca=/ca.pem\nport=3307\n')
        self.assertEqual(values['port'], '3307')
        client = bootstrap.Client(dict(values, **{'ssl-cert': '/cert.pem', 'ssl-key': '/key.pem'}), self.root)
        self.assertIn('ssl-verify-server-cert="true"\n', client.config('client'))
        for section in ('mydumper', 'myloader'):
            config = client.config(section)
            for line in ('ca=/ca.pem', 'cert=/cert.pem', 'key=/key.pem',
                         'ssl-mode=VERIFY_IDENTITY'):
                self.assertIn(line + '\n', config)
            self.assertNotIn('ssl-ca=', config)
        self.assertEqual(client.values['ssl-ca'], '/ca.pem')
        for section in ('client', 'mydumper', 'myloader'):
            self.assertIn('protocol="tcp"\n', client.config(section))
            local = bootstrap.Client({'user': 'root', 'socket': '/tmp/private.sock'}, self.root)
            self.assertIn('protocol="socket"\n', local.config(section))

    def test_reject_public_config_and_wrong_owner(self):
        content = '[client]\nuser=operator\nsocket=/tmp/db.sock\n'
        for mode in (0o644, 0o640, 0o606):
            with self.subTest(mode=oct(mode)):
                with self.assertRaisesRegex(RuntimeError, 'private'):
                    self.connection(content, mode)
        path = self.root / 'connection.cnf'
        path.chmod(0o600)
        with patch.object(bootstrap.os, 'geteuid', return_value=os.geteuid() + 1):
            with self.assertRaisesRegex(RuntimeError, 'owned'):
                bootstrap.read_connection(path)

    def test_reject_missing_tls_mixed_transports_and_invalid_configs(self):
        for content in ('user=operator\nhost=db.example\n', 'user=operator\nssl-ca=/ca.pem\n',
                        'user=operator\nsocket=/tmp/db.sock\nhost=localhost\n',
                        'user=operator\nsocket=/tmp/db.sock\nport=3306\n',
                        'socket=/tmp/db.sock\n', 'user=operator\nsocket=/tmp/db.sock\nexecute=DROP\n',
                        'user=operator\nhost=db.example\nssl-ca=/ca.pem\nport=0\n',
                        'user=operator\nhost=db.example\nssl-ca=/ca.pem\nport=65536\n',
                        'user=operator\nsocket=/tmp/db.sock\n[extra]\nkey=value\n'):
            with self.subTest(content=content):
                with self.assertRaises((RuntimeError, ValueError, configparser.Error)):
                    self.connection('[client]\n' + content)
        with self.assertRaisesRegex(RuntimeError, 'only a'):
            self.connection('[DEFAULT]\npassword=secret\n[client]\nuser=operator\nsocket=/tmp/db.sock\n')

    def test_invalid_config_does_not_echo_credentials(self):
        secret = 'not-for-diagnostics'
        with self.assertRaisesRegex(RuntimeError, 'Invalid connection configuration') as failure:
            self.connection('password=' + secret)
        self.assertNotIn(secret, str(failure.exception))

    def test_option_quoting_special_characters_and_reject_line_injection(self):
        value = ' space # ; = % "quote" \\ path\tend '
        expected = '" space # ; = % \\"quote\\" \\\\ path\tend "'
        self.assertEqual(bootstrap.option(value), expected)
        client = bootstrap.Client({'user': 'operator', 'socket': '/tmp/db.sock', 'password': value}, self.root)
        self.assertIn('password=' + expected + '\n', client.config('client'))
        for value in ('a\nb', 'a\rb', 'a\x00b'):
            with self.subTest(value=repr(value)):
                with self.assertRaisesRegex(RuntimeError, 'Multiline/NUL'):
                    bootstrap.option(value)

    def test_defaults_are_private_and_deleted(self):
        client = bootstrap.Client({'user': 'operator', 'socket': '/tmp/db.sock'}, self.root)
        with client.defaults('myloader') as path:
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
            self.assertEqual(path.read_text(), client.config('myloader'))
        self.assertFalse(path.exists())
        self.assertFalse(path.parent.exists())


class PreflightTest(TemporaryTest):
    def test_identifiers(self):
        for value in ('app', '_table', 'A9_$', 'a' * 64):
            with self.subTest(value=value):
                self.assertEqual(bootstrap.identifier(value), '`' + value + '`')
        for value in ('', 'a' * 65, '1table', 'two words', 'app.items', 'a`b', 'a;b', 'é', 'a\n'):
            with self.subTest(value=value):
                with self.assertRaisesRegex(RuntimeError, 'Unsupported identifier'):
                    bootstrap.identifier(value)

    def test_reserved_database_fails_before_side_effects(self):
        with patch.object(bootstrap, 'tools') as tools:
            for name in bootstrap.RESERVED:
                with self.subTest(name=name):
                    args = SimpleNamespace(database=name.upper())
                    with self.assertRaisesRegex(RuntimeError, 'Reserved bootstrap database'):
                        bootstrap.run(args)
            tools.assert_not_called()

    def test_snapshot_hashes_cover_data_and_reject_symlinks(self):
        dump = self.root / 'dump'
        dump.mkdir()
        (dump / 'metadata').write_text('metadata')
        data = dump / 'app.items.00001.sql'
        data.write_text('INSERT INTO items VALUES (1);')
        original = bootstrap.dump_files(dump)
        self.assertEqual(set(original), {'metadata', data.name})
        data.write_text('INSERT INTO items VALUES (2);')
        self.assertNotEqual(bootstrap.dump_files(dump), original)
        (dump / 'unexpected.sql').symlink_to(data)
        with self.assertRaisesRegex(RuntimeError, 'Unexpected snapshot entry'):
            bootstrap.dump_files(dump)

    def test_package_digest_mismatch_never_executes_tools(self):
        package = self.root / 'untrusted.deb'
        package.write_bytes(b'not the pinned release')
        with patch.object(bootstrap.subprocess, 'Popen') as popen, \
                patch.object(bootstrap.subprocess, 'run') as run:
            with self.assertRaisesRegex(RuntimeError, 'SHA256 mismatch'):
                bootstrap.tools(self.root, package)
            popen.assert_not_called()
            run.assert_not_called()

    def target(self, responses):
        client = Mock()
        client.query.side_effect = responses
        return client

    def test_target_requires_disabled_stopped_and_matching_case(self):
        for responses, message in (([[['1', '0']]], 'CDC OFF'),
                                   ([[['0', '1']]], 'matching lower_case'),
                                   ([[['0', '0']], [['Duckdb_cdc_state', 'RUNNING']]], 'STOPPED')):
            with self.subTest(responses=responses):
                client = self.target(responses)
                with self.assertRaisesRegex(RuntimeError, message):
                    bootstrap.target_status(client, 'app', {}, '0')

    def test_target_rejects_each_nonempty_cdc_state_table(self):
        for index, name in enumerate(('checkpoints', 'ddl_intents', 'ddl_recovery')):
            with self.subTest(name=name):
                client = self.target([[['0', '0']], [['Duckdb_cdc_state', 'STOPPED']]] +
                                     [[['0']]] * index + [[['1']], [['1']]])
                with self.assertRaisesRegex(RuntimeError, 'manual reconciliation: ' + name):
                    bootstrap.target_status(client, 'app', {}, '0')
                self.assertIn('`_duckdb_cdc`.`' + name + '`', client.query.call_args.args[0])

    def test_target_empty_existing_table_schema_and_engine(self):
        shape = [['6964', '696e74', 'NO', 'N', '', '']]
        tables = {'items': {'columns': shape, 'primary': [['6964']]}}
        prefix = [[['0', '0']], [['Duckdb_cdc_state', 'STOPPED']]] + [[['0']]] * 3
        cases = (([['items', 'DuckDB']], [['0']], shape, None),
                 ([['items', 'DuckDB']], [['1']], shape, 'must be empty'),
                 ([['items', 'InnoDB']], [['0']], shape, 'not DuckDB'),
                 ([['items', 'DuckDB']], [['0']], [], 'schema mismatch'),
                 ([['unexpected', 'DuckDB']], [['0']], shape, 'Unexpected target'))
        for existing, count, actual_shape, message in cases:
            with self.subTest(existing=existing, count=count, message=message):
                client = self.target(prefix + [existing, count, [['6964']]])
                with patch.object(bootstrap, 'columns', return_value=actual_shape):
                    if message:
                        with self.assertRaisesRegex(RuntimeError, message):
                            bootstrap.target_status(client, 'app', tables, '0')
                    else:
                        self.assertEqual(bootstrap.target_status(client, 'app', tables, '0'), {'items': 'DuckDB'})
                self.assertTrue(all(call.args[0].startswith(('SELECT ', 'SHOW '))
                                    for call in client.query.call_args_list))

    def test_target_rejects_missing_or_changed_primary_key(self):
        shape = [['6964', '696e74', 'NO', 'N', '', '']]
        for primary in ([], [['6F74686572']]):
            client = self.target([[['0', '0']], [['Duckdb_cdc_state', 'STOPPED']]] +
                                 [[['0']]] * 3 + [[['items', 'DuckDB']], [['0']], primary])
            with patch.object(bootstrap, 'columns', return_value=shape):
                with self.assertRaisesRegex(RuntimeError, 'PRIMARY KEY mismatch'):
                    bootstrap.target_status(client, 'app', {'items': {'columns': shape, 'primary': [['6964']]}}, '0')

    def test_target_allows_empty_checkpoint_and_absent_target_tables(self):
        client = self.target([[['0', '0']], [['Duckdb_cdc_state', 'STOPPED']],
                              [['1']], [['0']], [['0']], [['0']], []])
        self.assertEqual(bootstrap.target_status(client, 'app', {}, '0'), {})


class FailureStateTest(TemporaryTest):
    def setUp(self):
        super().setUp()
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.mocks = {}
        for name in ('tools', 'read_connection', 'Client', 'source_status', 'inventory',
                     'target_status', 'retained', 'columns', 'primary_key', 'run_tool'):
            self.mocks[name] = stack.enter_context(patch.object(bootstrap, name))
        self.source_info = {'host': 'source.example', 'port': 3306, 'case_mode': '0', 'server_id': '7'}
        self.tables = {'items': {'columns': [['id-shape']], 'primary': [['6964']]}}
        self.mocks['tools'].return_value = {'release': 'test-pinned'}
        self.mocks['source_status'].return_value = self.source_info
        self.mocks['inventory'].return_value = self.tables
        self.mocks['target_status'].return_value = {}
        self.mocks['columns'].return_value = self.tables['items']['columns']
        self.mocks['primary_key'].return_value = self.tables['items']['primary']
        self.args = SimpleNamespace(action='dump', database='app', ddl_frozen=True, threads=2,
                                    rows=10, work_dir=self.root / 'work', tools_dir=self.root / 'tools',
                                    tools_package=self.root / 'package.deb', source_config=self.root / 'source.cnf',
                                    target_config=self.root / 'target.cnf', min_free_gib=1,
                                    spool_directory=self.root / 'spool', stream=None)

    def manifest(self):
        return json.loads((self.args.work_dir / 'manifest.json').read_text())

    def fail_tool(self, expected_state):
        def fail(*args):
            self.assertEqual(self.manifest()['state'], expected_state)
            raise RuntimeError('injected tool failure')
        self.mocks['run_tool'].side_effect = fail

    def test_failed_dump_is_persisted_and_work_directory_cannot_be_reused(self):
        self.fail_tool('dumping')
        with self.assertRaisesRegex(RuntimeError, 'injected tool failure'):
            bootstrap.run(self.args)
        self.assertEqual(self.manifest()['state'], 'failed_dumping')
        self.assertEqual(stat.S_IMODE((self.args.work_dir / 'manifest.json').stat().st_mode), 0o600)
        self.assertFalse((self.args.work_dir / 'cdc-bootstrap.cnf').exists())
        self.mocks['run_tool'].reset_mock()
        with self.assertRaises(FileExistsError):
            bootstrap.run(self.args)
        self.args.action = 'load'
        with self.assertRaisesRegex(RuntimeError, 'Only a completed'):
            bootstrap.run(self.args)
        self.mocks['run_tool'].assert_not_called()
        self.assertEqual(self.manifest()['state'], 'failed_dumping')

    def test_failed_restore_is_persisted_and_refuses_second_restore(self):
        self.args.action = 'load'
        self.args.work_dir.mkdir(mode=0o700)
        dump = self.args.work_dir / 'dump'
        dump.mkdir()
        schema = dump / 'app.items-schema.sql'
        schema.write_text('CREATE TABLE items (id int PRIMARY KEY) ENGINE=InnoDB;')
        data = dump / 'app.items.00000.sql'
        data.write_text('INSERT INTO items VALUES (1);\n')
        manifest = {'state': 'dumped', 'database': 'app', 'source': self.source_info,
                    'tools': self.mocks['tools'].return_value,
                    'p0': {'file': 'source-bin.000001', 'position': 4},
                    'files': bootstrap.dump_files(dump),
                    'tables': {'items': dict(self.tables['items'], rows=1)}}
        bootstrap.save_manifest(self.args.work_dir, manifest)
        self.fail_tool('loading')
        with self.assertRaisesRegex(RuntimeError, 'injected tool failure'):
            bootstrap.run(self.args)
        saved = self.manifest()
        self.assertEqual(saved['state'], 'failed_loading')
        self.assertEqual(saved['p0'], manifest['p0'])
        self.assertEqual(data.read_text(), 'INSERT INTO items VALUES (1);\n')
        self.assertFalse((self.args.work_dir / 'cdc-bootstrap.cnf').exists())
        self.mocks['run_tool'].reset_mock()
        with self.assertRaisesRegex(RuntimeError, 'Only a completed'):
            bootstrap.run(self.args)
        self.mocks['run_tool'].assert_not_called()
        self.assertEqual(self.manifest(), saved)


if __name__ == '__main__':
    unittest.main()
