import ast
import json
import os
from pathlib import Path
import re
import statistics as st
import random
import hashlib
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).with_name('drain.py')
TREE = ast.parse(SOURCE.read_text())


def load(names, **scope):
    body = []
    for node in TREE.body:
        if isinstance(node, ast.FunctionDef) and node.name in names:
            body.append(node)
        elif isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id in names for t in node.targets):
            body.append(node)
    namespace = {'Path': Path, 're': re, 'os': os, 'json': json, 'time': time, 'st': st}
    namespace.update(scope)
    exec(compile(ast.Module(body=body, type_ignores=[]), str(SOURCE), 'exec'), namespace)
    return SimpleNamespace(**namespace)


class BuildCommitTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.module = self.directory / 'ha_duckdb.so'
        self.module.write_bytes(b'module')
        self.drain = load({'module_commit', 'BUILD_REVISION_KEYS'}, run=None)

    def test_checkout_head_is_not_taken_for_the_build(self):
        (self.directory / '.git').mkdir()
        self.assertIsNone(self.drain.module_commit(self.module, 'engine'))

    def test_build_info_revision_is_used(self):
        (self.directory / 'BUILD_INFO').write_text('engine_rev: 6a8b2370f015\nplugin_rev: unknown\n')
        self.assertEqual(self.drain.module_commit(self.module, 'engine'), '6a8b2370f015')
        self.assertIsNone(self.drain.module_commit(self.module, 'dt'))

    def test_unknown_revision_stays_unknown(self):
        (self.directory / 'BUILD_INFO').write_text('engine_rev: unknown\n')
        self.assertIsNone(self.drain.module_commit(self.module, 'engine'))


class SourceHeadTest(unittest.TestCase):
    def status(self, file, position, applied, received, buffered='0', state='RUNNING'):
        return {'duckdb_cdc_state': state, 'duckdb_cdc_received_file': file, 'duckdb_cdc_received_position': position,
                'duckdb_cdc_applied': str(applied), 'duckdb_cdc_received': str(received),
                'duckdb_cdc_buffered_records': buffered}

    def reach(self, statuses, timeout=600):
        queue = list(statuses)
        calls = []
        drain = load({'reach_source_head'}, head=lambda base: ['bin.000002', '900'], status=lambda base: calls.append(1) or queue.pop(0),
                     time=SimpleNamespace(monotonic=lambda: len(calls) * 100.0, sleep=lambda x: None), log=lambda *x: None)
        return drain.reach_source_head(None, timeout), len(calls)

    def test_applied_equal_to_received_is_not_enough(self):
        head, calls = self.reach([self.status('bin.000002', '500', 10, 10), self.status('bin.000002', '900', 10, 12),
                                  self.status('bin.000002', '900', 12, 12)])
        self.assertEqual((head, calls), (['bin.000002', '900'], 3))

    def test_receive_buffer_must_be_empty(self):
        _, calls = self.reach([self.status('bin.000002', '900', 12, 12, buffered='3'), self.status('bin.000002', '900', 12, 12)])
        self.assertEqual(calls, 2)

    def test_error_state_is_fatal(self):
        with self.assertRaises(RuntimeError):
            self.reach([self.status('bin.000002', '500', 1, 1, state='ERROR')])

    def test_position_never_reached_times_out(self):
        with self.assertRaises(RuntimeError):
            self.reach([self.status('bin.000002', '500', 1, 1)] * 20, timeout=250)


class TextWritersTest(unittest.TestCase):
    NAMES = {'start_text_writers', 'text_rate', 'stop_text_writers', 'check_text_writers', 'text_key', 'TEXT_TABLE', 'TEXT_WRITERS'}

    def writers(self, executor, rate, rows=100, seconds=0.5):
        drain = load(self.NAMES, sql=executor, random=random, threading=threading)
        state = {'tx': 0}
        stop, workers = drain.start_text_writers(None, rows, rate, state)
        time.sleep(seconds)
        drain.stop_text_writers(stop, workers)
        return drain, state, workers

    def test_rate_is_shared_by_both_writers(self):
        statements = []
        drain, state, workers = self.writers(lambda base, node, query: statements.append(query), 40)
        self.assertLessEqual(state['tx'], 40 * 0.5 + 4)
        self.assertGreaterEqual(state['tx'], 8)
        drain.check_text_writers(state, workers)

    def test_delete_and_insert_share_one_transaction(self):
        statements = []
        self.writers(lambda base, node, query: statements.append(query), 2000, seconds=1)
        replaced = [q for q in statements if 'DELETE' in q]
        self.assertTrue(replaced)
        for query in replaced:
            self.assertTrue(query.startswith('START TRANSACTION; DELETE'))
            self.assertTrue(query.endswith('; COMMIT'))
            self.assertEqual(query.count('INSERT'), 1)

    def test_writers_use_disjoint_keys(self):
        seen = {0: set(), 1: set()}
        lock = threading.Lock()

        def execute(base, node, query):
            key = int(re.search(r"k1='a(\d+)'", query).group(1))
            with lock:
                seen[key % 2].add(key)
        self.writers(execute, 2000, rows=50, seconds=0.5)
        self.assertTrue(seen[0] and seen[1])

    def test_failures_are_counted_and_fail_the_run(self):
        def execute(base, node, query):
            raise RuntimeError('lock wait timeout')
        drain, state, workers = self.writers(execute, 100)
        self.assertGreater(state['errors'], 0)
        self.assertEqual(state['tx'], 0)
        with self.assertRaisesRegex(RuntimeError, 'lock wait timeout'):
            drain.check_text_writers(state, workers)

    def test_a_writer_that_does_not_stop_is_reported(self):
        drain = load(self.NAMES)
        release = threading.Event()
        worker = threading.Thread(target=release.wait, daemon=True)
        worker.start()
        self.addCleanup(release.set)
        with self.assertRaisesRegex(RuntimeError, 'did not stop'):
            drain.check_text_writers({'tx': 5, 'errors': 0}, [worker])

    def test_a_run_without_transactions_is_not_successful(self):
        drain = load(self.NAMES)
        with self.assertRaises(RuntimeError):
            drain.check_text_writers({'tx': 0, 'errors': 0}, [])


class FixtureTablesTest(unittest.TestCase):
    NAMES = {'fixture_tables', 'check_fixture', 'table_hash', 'table_order', 'TEXT_TABLE'}

    def drain(self, **args):
        scope = {'a': SimpleNamespace(tables=2, rows=10, text_rows=0, **args), 'sql': lambda base, node, query: 'sbtest1\nsbtest2\nsbtest_txt',
                 'hash_table': lambda base, node, name: node + ':' + name}
        return load(self.NAMES, **scope)

    def test_hash_covers_every_listed_table(self):
        drain = self.drain()
        self.assertEqual(drain.table_hash(None, 'target', ['sbtest1', 'sbtest_txt']),
                         {'sbtest1': 'target:sbtest1', 'sbtest_txt': 'target:sbtest_txt'})

    def test_recorded_table_list_is_used(self):
        self.assertEqual(self.drain().fixture_tables(None, {'table_names': ['sbtest1', 'sbtest_txt']}), ['sbtest1', 'sbtest_txt'])

    def test_legacy_fixture_lists_the_source_tables(self):
        self.assertEqual(self.drain().fixture_tables(None, {'tables': 2}), ['sbtest1', 'sbtest2', 'sbtest_txt'])

    def test_text_table_is_ordered_by_its_key(self):
        drain = self.drain()
        self.assertEqual((drain.table_order('sbtest_txt'), drain.table_order('sbtest3')), ('k1, k2', 'id'))

    def test_table_count_mismatch_is_rejected(self):
        with self.assertRaises(SystemExit):
            self.drain().check_fixture({'tables': 4, 'rows': 10, 'table_names': []})

    def test_row_count_checked_only_when_asked(self):
        drain = self.drain()
        drain.check_fixture({'tables': 2, 'rows': 99, 'table_names': []})
        with self.assertRaises(SystemExit):
            drain.check_fixture({'tables': 2, 'rows': 99, 'table_names': []}, rows=True)

    def test_text_rows_need_a_prepared_text_table(self):
        drain = load(self.NAMES, a=SimpleNamespace(tables=2, rows=10, text_rows=5))
        with self.assertRaises(SystemExit):
            drain.check_fixture({'tables': 2, 'rows': 10, 'table_names': ['sbtest1', 'sbtest2']})
        drain.check_fixture({'tables': 2, 'rows': 10, 'table_names': ['sbtest1', 'sbtest2', 'sbtest_txt']})


class OptionsTest(unittest.TestCase):
    NAMES = {'sysbench_args', 'apply_target_sql', 'validate_args', 'SOURCE_PORT', 'PASSWORD'}

    def drain(self, **args):
        values = dict(command='live', tables=2, rows=10, delete_inserts=1, sysbench_extra=[], target_sql=[], resume=False, series='')
        values.update(args)
        executed = []
        drain = load(self.NAMES, a=SimpleNamespace(**values), SOURCE_PORT=1, PASSWORD='x',
                     sql=lambda base, node, query: executed.append((node, query)))
        return drain, executed

    def test_delete_inserts_zero_reaches_every_workload_command(self):
        drain, _ = self.drain(delete_inserts=0, sysbench_extra=['--foo=1'])
        command = drain.sysbench_args('w.lua', ['--threads=4', 'run'])
        self.assertIn('--delete-inserts=0', command)
        self.assertNotIn('--delete-inserts=1', command)
        self.assertEqual(command[-2:], ['--threads=4', 'run'])
        self.assertLess(command.index('--foo=1'), command.index('--threads=4'))

    def test_target_sql_runs_in_order_on_the_target(self):
        drain, executed = self.drain(target_sql=['SET GLOBAL x=1', 'SET GLOBAL y=2'])
        drain.apply_target_sql('base')
        self.assertEqual(executed, [('target', 'SET GLOBAL x=1'), ('target', 'SET GLOBAL y=2')])

    def test_prepare_rejects_target_sql(self):
        drain, _ = self.drain(command='prepare', target_sql=['SET GLOBAL x=1'])
        with self.assertRaises(SystemExit):
            drain.validate_args()
        self.drain(command='prepare')[0].validate_args()
        self.drain(target_sql=['SET GLOBAL x=1'])[0].validate_args()


class CountersTest(unittest.TestCase):
    def setUp(self):
        self.drain = load({'GAUGES', 'GAUGE_PREFIXES', 'is_gauge', 'split_status', 'switch_delta'})

    def test_new_thread_counts_all_its_switches(self):
        delta, new, exited = self.drain.switch_delta({'1': ('main', 10, 1)}, {'1': ('main', 15, 1), '2': ('ahead', 40, 3)})
        self.assertEqual(delta, {'1': ('main', 5, 0), '2': ('ahead', 40, 3)})
        self.assertEqual((new, exited), (1, 0))

    def test_exited_threads_are_reported(self):
        delta, new, exited = self.drain.switch_delta({'1': ('main', 10, 1), '2': ('ahead', 4, 0)}, {'1': ('main', 12, 1)})
        self.assertEqual((delta, new, exited), ({'1': ('main', 2, 0)}, 0, 1))

    def test_reused_thread_id_with_another_name_is_a_new_thread(self):
        delta, new, exited = self.drain.switch_delta({'2': ('ahead', 400, 9)}, {'2': ('flush', 7, 2)})
        self.assertEqual((delta, new, exited), ({'2': ('flush', 7, 2)}, 1, 1))

    def test_gauges_are_kept_apart_from_counters(self):
        before = {'duckdb_cdc_applied': '10', 'duckdb_cdc_pending_records': '50', 'duckdb_cdc_received_position': '100',
                  'duckdb_cdc_state': 'RUNNING', 'duckdb_cdc_last_apply_us': '7', 'duckdb_cdc_apply_us': '1000'}
        after = {'duckdb_cdc_applied': '30', 'duckdb_cdc_pending_records': '5', 'duckdb_cdc_received_position': '900',
                 'duckdb_cdc_state': 'RUNNING', 'duckdb_cdc_last_apply_us': '9', 'duckdb_cdc_apply_us': '3500'}
        counters, gauges, resets = self.drain.split_status(before, after)
        self.assertEqual(counters, {'duckdb_cdc_applied': 20, 'duckdb_cdc_apply_us': 2500})
        self.assertEqual(gauges['duckdb_cdc_pending_records'], {'before': '50', 'after': '5'})
        self.assertEqual(gauges['duckdb_cdc_received_position']['after'], '900')
        self.assertIn('duckdb_cdc_last_apply_us', gauges)
        self.assertEqual(resets, {})

    def test_a_counter_that_went_down_is_a_reset(self):
        counters, _, resets = self.drain.split_status({'duckdb_cdc_batches': '90'}, {'duckdb_cdc_batches': '4'})
        self.assertEqual((counters, resets), ({}, {'duckdb_cdc_batches': {'before': 90, 'after': 4}}))


class ResumeTest(unittest.TestCase):
    NAMES = {'RESUME_IGNORED', 'fixture_identity', 'comparable_args', 'resume_candidates', 'compatible', 'resumed',
             'sha256_file', 'variant_modules', 'validate_args'}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'fixture').mkdir()
        (self.root / 'fixture' / 'meta.json').write_text('{"rows": 10}')
        (self.root / 'runs').mkdir()
        self.engine = self.root / 'ha_duckdb.so'
        self.dt = self.root / 'duckdb_cdc.so'
        self.server = self.root / 'mariadbd'
        for module in (self.engine, self.dt, self.server):
            module.write_bytes(module.name.encode())
        self.args = SimpleNamespace(command='drain', root=self.root, rows=10, tables=2, rate=100, workload='write', series='s',
                                    resume=True, runs=2, variants='new', extra=[], target_sql=[])
        self.drain = self.load()
        self.path = self.root / 'runs' / 's-drain-new-r0.json'

    def load(self):
        return load(self.NAMES, a=self.args, FIX=self.root / 'fixture', SERVER=str(self.server),
                    PLUGINS={'new': (self.engine, self.dt)}, hashlib=hashlib)

    def payload(self, **changes):
        sha = lambda path: hashlib.sha256(Path(path).read_bytes()).hexdigest()
        payload = {'command': 'drain', 'meta': {'fixture_sha256': sha(self.root / 'fixture' / 'meta.json')},
                   'args': json.loads(json.dumps(vars(self.args), default=str)),
                   'fingerprint': {'engine_sha256': sha(self.engine), 'dt_sha256': sha(self.dt), 'server_sha256': sha(self.server)},
                   'results': [{'variant': 'new', 'run': 0, 'hash_ok': True, 'tx_per_s': 5, 'run_id': 's-drain-new-r0'}]}
        payload.update(changes)
        return payload

    def write(self, payload, path=None):
        (path or self.path).write_text(json.dumps(payload))

    def test_matching_result_is_reused(self):
        self.write(self.payload())
        self.assertEqual(self.drain.resumed(self.path, 'new', 'drain', 0)['tx_per_s'], 5)

    def test_empty_json_is_rejected_even_without_modules(self):
        self.write({})
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_missing_or_changed_modules_are_rejected(self):
        self.write(self.payload())
        self.dt.write_bytes(b'rebuilt')
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))
        self.dt.unlink()
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_unrecorded_module_hash_is_rejected(self):
        payload = self.payload()
        payload['fingerprint']['dt_sha256'] = None
        self.write(payload)
        self.dt.unlink()
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_failed_hash_check_is_rejected(self):
        payload = self.payload()
        payload['results'][0]['hash_ok'] = False
        self.write(payload)
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_other_workload_or_settings_are_rejected(self):
        for key, value in (('workload', 'insert'), ('rate', 5), ('extra', ['--x=1']), ('rows', 99)):
            payload = self.payload()
            payload['args'][key] = value
            self.write(payload)
            self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0), key)

    def test_series_and_run_count_may_differ(self):
        payload = self.payload()
        payload['args'].update(runs=9, variants='new,base', resume=False)
        self.write(payload)
        self.assertIsNotNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_other_fixture_is_rejected(self):
        self.write(self.payload())
        (self.root / 'fixture' / 'meta.json').write_text('{"rows": 11}')
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_other_command_variant_or_run_is_rejected(self):
        self.write(self.payload(command='live'))
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))
        self.write(self.payload())
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 1))
        self.assertIsNone(self.drain.resumed(self.path, 'base', 'drain', 0))

    def test_changed_server_is_rejected(self):
        self.write(self.payload())
        self.server.write_bytes(b'upgraded')
        self.assertIsNone(self.drain.resumed(self.path, 'new', 'drain', 0))

    def test_compatible_result_next_to_an_incompatible_one_is_found(self):
        self.write(self.payload(command='live'))
        newer = self.payload()
        newer['results'][0]['tx_per_s'] = 7
        self.write(newer, self.root / 'runs' / 's-drain-new-r0-1.json')
        self.assertEqual(self.drain.resumed(self.path, 'new', 'drain', 0)['tx_per_s'], 7)

    def test_other_runs_are_not_candidates(self):
        self.write(self.payload(), self.root / 'runs' / 's-drain-new-r0-extra.json')
        self.assertEqual(self.drain.resume_candidates(self.path), [])

    def test_resume_needs_a_series(self):
        self.args.series = ''
        with self.assertRaises(SystemExit):
            self.load().validate_args()


class WriteRunTest(unittest.TestCase):
    def test_existing_result_is_never_overwritten(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'fixture').mkdir()
            (root / 'fixture' / 'meta.json').write_text('{}')
            args = SimpleNamespace(series='s', resume=True, root=root)
            drain = load({'write_run', 'fixture_identity', 'sha256_file'}, a=args, ROOT=root, FIX=root / 'fixture', hashlib=hashlib,
                         fingerprint=lambda variant: {}, machine=lambda: {}, log=lambda *x: None)
            ids = [drain.write_run('drain', {'variant': 'new', 'run': 0}, {}) for _ in range(2)]
            self.assertEqual(ids, ['s-drain-new-r0', 's-drain-new-r0-1'])
            self.assertEqual(len(list((root / 'runs').glob('*.json'))), 2)


if __name__ == '__main__':
    unittest.main()
