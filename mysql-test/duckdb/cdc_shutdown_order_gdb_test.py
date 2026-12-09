import ast
import io
import json
from pathlib import Path
import queue
import re
import shlex
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock


PATH = Path(__file__).with_name('cdc_shutdown_order_gdb.py')
TREE = ast.parse(PATH.read_text())
DECLARATIONS = ast.Module(body=[node for node in TREE.body if isinstance(node, ast.ClassDef) or
    (isinstance(node, ast.Assign) and any(isinstance(target, ast.Name) and target.id == 'CHECKPOINT_SQL_PREFIX'
                                        for target in node.targets))], type_ignores=[])
NAMESPACE = dict(globals(), c=SimpleNamespace(ROOT=Path('/tmp/unit-gdb-artifacts')))
exec(compile(DECLARATIONS, str(PATH), 'exec'), NAMESPACE)
Gdb = NAMESPACE['Gdb']


class GdbTest(unittest.TestCase):
    def debugger(self):
        debugger = Gdb.__new__(Gdb)
        debugger.lines = queue.Queue()
        debugger.events = []
        debugger.token = 0
        debugger.breakpoint = None
        debugger.log = io.StringIO()
        debugger.proc = SimpleNamespace(stdin=io.StringIO())
        return debugger

    def checkpoint_condition(self):
        debugger = self.debugger()
        debugger.command = Mock(return_value='1^done,bkpt={number="7",addr="<PENDING>"}')
        debugger.break_checkpoint()
        command = shlex.split(debugger.command.call_args.args[0])
        self.assertEqual(command[:3], ['-break-insert', '-f', '-c'])
        self.assertEqual(command[-1], 'myduck::cdc::Link::Sql')
        self.assertEqual(debugger.breakpoint, '7')
        return command[3].replace('&&', 'and')

    def matches(self, condition, text):
        sql = SimpleNamespace(_M_dataplus=SimpleNamespace(_M_p=text.encode() + b'\0'))
        return eval(condition, {'__builtins__': {}}, {'sql': sql})

    def test_checkpoint_delete_matches(self):
        condition = self.checkpoint_condition()
        self.assertTrue(self.matches(condition, "DELETE FROM `_duckdb_cdc`.`checkpoints` WHERE `stream`=X'73'"))

    def test_unrelated_sql_does_not_match(self):
        condition = self.checkpoint_condition()
        for sql in ('', 'D', 'DELETE', 'DELETE FROM cdc_test.t WHERE id=1',
                    'DELETE FROM `_duckdb_cdc`.`ddl_recovery` WHERE `stream`=1',
                    'DELETE FROM `_duckdb_cdc`.`checkpoints_old` WHERE id=1',
                    'INSERT INTO `_duckdb_cdc`.`checkpoints` VALUES(1)',
                    'UPDATE `_duckdb_cdc`.`checkpoints` SET `sequence`=1'):
            with self.subTest(sql=sql):
                self.assertFalse(self.matches(condition, sql))

    def test_receive_timeout_has_diagnostic_path(self):
        debugger = self.debugger()
        with self.assertRaisesRegex(TimeoutError, '/tmp/unit-gdb-artifacts/gdb-mi.log'):
            debugger.receive(0)

    def test_event_timeout_has_diagnostic_path(self):
        debugger = self.debugger()
        with self.assertRaisesRegex(TimeoutError, '/tmp/unit-gdb-artifacts/gdb-mi.log'):
            debugger.event(lambda line: 'breakpoint-hit' in line, 0)

    def test_command_timeout_has_diagnostic_path(self):
        debugger = self.debugger()
        with self.assertRaisesRegex(TimeoutError, '/tmp/unit-gdb-artifacts/gdb-mi.log'):
            debugger.command('-thread-info', timeout=0)

    def test_cached_breakpoint_event_is_returned(self):
        debugger = self.debugger()
        event = '*stopped,reason="breakpoint-hit",bkptno="7",thread-id="3"'
        debugger.events.append(event)
        self.assertEqual(debugger.event(lambda line: 'breakpoint-hit' in line, 0), event)

    def test_gdb_eof_is_not_reported_as_timeout(self):
        debugger = self.debugger()
        debugger.lines.put(None)
        with self.assertRaisesRegex(RuntimeError, 'GDB ended unexpectedly'):
            debugger.receive(0)


if __name__ == '__main__':
    unittest.main()
