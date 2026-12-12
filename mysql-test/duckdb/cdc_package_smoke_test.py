import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('cdc_package_smoke', Path(__file__).with_name('cdc_package_smoke.py'))
smoke = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(smoke)
PLUGINS = sorted(smoke.ENGINE_PLUGINS)
ENGINE_CONFIG = ''.join('plugin-load-add=' + name + '=ha_duckdb.so\n' for name in PLUGINS)


class SmokeTest(unittest.TestCase):
    def run_smoke(self, engine_only=False, engine_maturity='STABLE', cdc_maturity='STABLE'):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            engine, cdc, artifacts = (root / name for name in ('engine', 'cdc', 'artifacts'))
            for path in (engine, cdc, artifacts):
                path.mkdir()
            (engine / 'ha_duckdb.so').write_bytes(b'engine')
            (engine / 'duckdb.cnf').write_text(ENGINE_CONFIG)
            (cdc / 'duckdb_cdc.so').write_bytes(b'cdc')
            state, commands = {}, []

            def launch(command, **kwargs):
                commands.append(command)
                state['cdc'] = '--plugin-load-add=DUCKDB_CDC=duckdb_cdc.so' in command
                process = Mock(returncode=None)
                process.poll.side_effect = lambda: process.returncode
                process.send_signal.side_effect = lambda value: setattr(process, 'returncode', 0)
                process.wait.side_effect = lambda **kwargs: process.returncode
                return process

            def run(command, **kwargs):
                if command[0] == 'mariadb-install-db':
                    output = ''
                else:
                    query = command[-1]
                    if query == 'SELECT 1':
                        output = '1\n'
                    elif query == 'SELECT @@plugin_maturity':
                        output = 'stable\n'
                    elif "WHERE PLUGIN_LIBRARY='ha_duckdb.so'" in query:
                        output = ''.join(name + '\tACTIVE\t' + engine_maturity + '\n' for name in PLUGINS)
                    elif "WHERE PLUGIN_NAME='DUCKDB_CDC'" in query:
                        output = 'duckdb_cdc.so\tACTIVE\t' + cdc_maturity + '\n' if state['cdc'] else ''
                    elif query == 'SELECT @@global.duckdb_quack_enabled':
                        output = '0\n'
                    elif "LIKE 'Duckdb_quack_running'" in query:
                        output = 'Duckdb_quack_running\tOFF\n'
                    elif query.startswith('CREATE DATABASE package_smoke;'):
                        output = ''
                    elif query == 'SELECT @@global.duckdb_cdc_enabled':
                        output = '0\n'
                    elif "LIKE 'Duckdb_cdc_%'" in query:
                        output = 'Duckdb_cdc_state\tSTOPPED\nDuckdb_cdc_source_connected\t0\nDuckdb_cdc_error\t\n'
                    elif query == 'SELECT id FROM package_smoke.t':
                        output = '7\n'
                    else:
                        raise AssertionError(query)
                return subprocess.CompletedProcess(command, 0, output, '')

            args = ['cdc_package_smoke.py', str(engine)] + (['--engine-only'] if engine_only else ['--cdc-prefix', str(cdc)])
            with patch.object(sys, 'argv', args), \
                    patch.object(smoke.tempfile, 'mkdtemp', return_value=str(artifacts)), \
                    patch.object(smoke.shutil, 'which', return_value=None), \
                    patch.object(smoke.subprocess, 'Popen', side_effect=launch), \
                    patch.object(smoke.subprocess, 'run', side_effect=run), \
                    patch.object(smoke.time, 'sleep'), contextlib.redirect_stdout(io.StringIO()):
                code = smoke.main()
            return code, json.loads((artifacts / 'summary.json').read_text()), commands

    def test_stable_engine_only(self):
        code, summary, commands = self.run_smoke(engine_only=True)
        self.assertEqual(code, 0, summary.get('error'))
        self.assertEqual(summary['status'], 'passed')
        self.assertEqual(len(commands), 1)
        self.assertTrue(all('--plugin-maturity=stable' in command for command in commands))

    def test_stable_pair_defaults_off(self):
        code, summary, commands = self.run_smoke()
        self.assertEqual(code, 0, summary.get('error'))
        self.assertEqual(len(commands), 2)
        self.assertTrue(all('--plugin-maturity=stable' in command for command in commands))
        self.assertEqual(len(summary['cdc_samples']), 10)
        self.assertTrue(all(row['duckdb_cdc_state'] == 'STOPPED' for row in summary['cdc_samples']))

    def test_reject_gamma_engine(self):
        code, summary, _ = self.run_smoke(engine_maturity='GAMMA')
        self.assertEqual(code, 1)
        self.assertIn('GAMMA', summary['error'])
        self.assertTrue(any('STABLE' in str(check['expected']) for check in summary['checks'] if 'expected' in check))

    def test_reject_gamma_cdc(self):
        code, summary, _ = self.run_smoke(cdc_maturity='GAMMA')
        self.assertEqual(code, 1)
        self.assertIn('CDC descriptors', summary['error'])
        self.assertIn('STABLE', summary['error'])


class ManifestTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / 'cdc'
        self.source.mkdir()
        self.build = self.root / 'build'
        self.sdk = self.root / 'sdk'
        self.sdk.mkdir()
        self.header = self.sdk / 'duckdb_plugin_api.h'
        self.version = 42
        self.header.write_text('#define DUCKDB_PLUGIN_API_VERSION ' + str(self.version) + 'U\n')
        cmake = (ROOT / 'CMakeLists.txt').read_text()
        start = cmake.index('IF(CPACK_DEBIAN_PACKAGE_DEPENDS)')
        end = cmake.index('INSTALL(FILES "${CMAKE_CURRENT_BINARY_DIR}/duckdb-cdc-pair.txt"')
        (self.source / 'CMakeLists.txt').write_text(
            'cmake_minimum_required(VERSION 3.12)\nproject(pair_test NONE)\n'
            'set(DUCKDB_PLUGIN_VERSION "test-version")\nset(SERVER_VERSION "test-server")\n'
            'set(DUCKDB_ENGINE_INCLUDE_DIR "' + self.sdk.as_posix() + '")\n' + cmake[start:end])

    def configure(self):
        return subprocess.run(['cmake', '-S', str(self.source), '-B', str(self.build)], capture_output=True, text=True)

    def manifest(self):
        return dict(line.split('=', 1) for line in (self.build / 'duckdb-cdc-pair.txt').read_text().splitlines())

    def test_current_header_abi(self):
        result = self.configure()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.manifest()['api'], str(self.version))
        self.assertEqual(self.manifest()['version'], 'test-version')

    def test_exact_sdk_compatibility(self):
        cmake = (ROOT / 'CMakeLists.txt').read_text()
        start = cmake.index('IF(NOT "${DUCKDB_ENGINE_PLUGIN_VERSION}"')
        end = cmake.index('INCLUDE(CheckCXXCompilerFlag)')
        script = self.root / 'sdk-check.cmake'
        for plugin, server, valid in (('2.0.1-2', '13.2.2', True),
                                      ('2.0.1-1', '13.2.2', False),
                                      ('2.0.1-20', '13.2.2', False),
                                      ('2.0.1-2', '13.2.3', False)):
            with self.subTest(plugin=plugin, server=server):
                script.write_text(
                    'set(DUCKDB_PLUGIN_VERSION "2.0.1-2")\nset(SERVER_VERSION "13.2.2")\n'
                    'set(DUCKDB_ENGINE_PLUGIN_VERSION "' + plugin + '")\n'
                    'set(DUCKDB_ENGINE_SERVER_VERSION "' + server + '")\n' + cmake[start:end] +
                    'if(NOT DUCKDB_PLUGIN_CMAKE_VERSION STREQUAL "2.0.1")\n'
                    'message(FATAL_ERROR "Expected numeric CMake version")\nendif()\n')
                result = subprocess.run(['cmake', '-P', str(script)], capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, valid, result.stdout + result.stderr)
                if not valid:
                    self.assertIn('SDK', result.stdout + result.stderr)

    def test_header_change_regenerates_manifest(self):
        result = self.configure()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.header.write_text('#define DUCKDB_PLUGIN_API_VERSION ' + str(self.version + 1) + 'U\n')
        result = subprocess.run(['cmake', '--build', str(self.build)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.manifest()['api'], str(self.version + 1))

    def test_invalid_or_duplicate_abi_fails_configure(self):
        for content in ('', '#define DUCKDB_PLUGIN_API_VERSION invalid\n',
                        '#define DUCKDB_PLUGIN_API_VERSION 5U\n#define DUCKDB_PLUGIN_API_VERSION 6U\n'):
            with self.subTest(content=content):
                self.header.write_text(content)
                result = self.configure()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('DUCKDB_PLUGIN_API_VERSION', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
