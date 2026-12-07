import argparse
import getpass
import json
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time


ENGINE_PLUGINS = set(('DUCKDB RUN_IN_DUCKDB QUACK_BRIDGE_TEST DUCKDB_LOAD_PARQUET '
                      'DUCKDB_LOAD_CSV DUCKDB_LOAD_JSON DUCKDB_EXPORT_PARQUET '
                      'DUCKDB_EXPORT_CSV DUCKDB_EXPORT_JSON DUCKDB_EXPORT_DATABASE '
                      'DUCKDB_CHECKPOINT DUCKDB_ANALYZE DUCKDB_FILE_SIZE DUCKDB_SETTING '
                      'DUCKDB_LOADED_EXTENSIONS').split())


def main():
    parser = argparse.ArgumentParser(description='Smoke-test extracted engine/CDC packages; retain all artifacts.')
    parser.add_argument('prefix', type=Path, help='extracted engine installation prefix, not an archive')
    phases = parser.add_mutually_exclusive_group()
    phases.add_argument('--cdc-prefix', type=Path, help='extracted CDC prefix; default: search engine prefix')
    phases.add_argument('--engine-only', action='store_true', help='test only the engine baseline, without CDC')
    parser.add_argument('--server', default='/usr/sbin/mariadbd')
    parser.add_argument('--install-db', default='mariadb-install-db')
    parser.add_argument('--install-db-arg', action='append', default=[])
    parser.add_argument('--client', default='mariadb')
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix='cdc-package-', dir='/tmp'))
    summary = {'artifacts': str(root), 'status': 'running', 'checks': [], 'commands': [], 'server_exits': []}
    proc, phase = None, 'setup'

    def check(name, actual, expected=True):
        summary['checks'].append({'name': name, 'actual': actual, 'expected': expected})
        if actual != expected:
            raise RuntimeError(f'{name}: {actual!r} != {expected!r}')

    def run(command, timeout=30):
        entry = {'argv': command}
        summary['commands'].append(entry)
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout, cwd=root)
        entry['exitcode'] = result.returncode
        with (root / 'commands.log').open('a') as log:
            log.write(json.dumps(entry) + '\n' + result.stdout[-16384:] + result.stderr + '\n')
        return result

    def sql(query, required=True):
        result = run([args.client, '--no-defaults', '--protocol=SOCKET', '--socket=' + str(root / 'server.sock'),
                      '-uroot', '--batch', '--skip-column-names', '--raw', '--skip-reconnect', '-e', query], 5)
        if required and result.returncode:
            raise RuntimeError(result.stderr)
        return result

    def stop():
        if proc is None:
            return
        forced = False
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                forced = True
                proc.kill()
                proc.wait(timeout=20)
        summary['server_exits'].append({'phase': phase, 'exitcode': proc.returncode, 'forced_kill': forced})
        check(phase + ' graceful shutdown', forced, False)
        check(phase + ' exitcode', proc.returncode, 0)

    try:
        prefix = args.prefix.resolve()
        check('prefix is directory', prefix.is_dir())
        found = {}
        for name in ('ha_duckdb.so', 'duckdb.cnf'):
            matches = [p for p in prefix.rglob(name) if p.is_file()]
            check(name + ' count', len(matches), 1)
            found[name] = matches[0]
        plugin, config = found['ha_duckdb.so'], found['duckdb.cnf']
        summary.update(plugin=str(plugin), config=str(config), engine_only=args.engine_only)
        modules = [plugin]
        if not args.engine_only:
            cdc_prefix = (args.cdc_prefix or prefix).resolve()
            check('CDC prefix is directory', cdc_prefix.is_dir())
            matches = [p for p in cdc_prefix.rglob('duckdb_cdc.so') if p.is_file()]
            check('duckdb_cdc.so count (use --engine-only to skip CDC)', len(matches), 1)
            cdc_plugin = matches[0]
            summary['cdc_plugin'] = str(cdc_plugin)
            modules.append(cdc_plugin)
        else:
            summary['checks'].append({'name': 'CDC phase', 'status': 'SKIPPED', 'reason': '--engine-only'})
        plugin_dir = root / 'plugins'
        plugin_dir.mkdir()
        (plugin_dir / 'ha_duckdb.so').symlink_to(plugin.resolve())
        nm, readelf = shutil.which('nm'), shutil.which('readelf')
        for module in modules:
            if nm:
                result = run([nm, '-D', '--defined-only', str(module)])
                check(module.name + ' nm exitcode', result.returncode, 0)
                exports = [line.split()[-1].split('@')[0] for line in result.stdout.splitlines() if line.split()]
                check(module.name + ' Connector/C private exports',
                      sorted(set(exports) & {'mysql_init', 'mariadb_rpl_fetch'}), [])
            else:
                summary['checks'].append({'name': module.name + ' Connector/C private exports',
                                          'status': 'SKIPPED', 'reason': 'nm unavailable'})
            if readelf:
                result = run([readelf, '-d', str(module)])
                check(module.name + ' readelf exitcode', result.returncode, 0)
                check(module.name + ' no libmariadb DT_NEEDED',
                      bool(re.search(r'\(NEEDED\).*\[libmariadb[^]]*\]', result.stdout)), False)
            else:
                summary['checks'].append({'name': module.name + ' no libmariadb DT_NEEDED',
                                          'status': 'SKIPPED', 'reason': 'readelf unavailable'})
        user = getpass.getuser()
        result = run([args.install_db, '--no-defaults', '--user=' + user, '--datadir=' + str(root / 'data'),
                      '--skip-test-db', '--auth-root-authentication-method=normal',
                      '--innodb-buffer-pool-size=64M'] + args.install_db_arg, 120)
        check('initialize datadir', result.returncode, 0)
        base = [args.server, '--defaults-file=' + str(config), '--user=' + user,
                '--plugin-dir=' + str(plugin_dir), '--datadir=' + str(root / 'data'),
                '--socket=' + str(root / 'server.sock'), '--pid-file=' + str(root / 'server.pid'),
                '--tmpdir=' + str(root), '--skip-networking', '--skip-log-bin',
                '--innodb-buffer-pool-size=64M', '--character-set-server=utf8mb4',
                '--collation-server=utf8mb4_general_ci', '--duckdb-memory-limit=512M', '--plugin-maturity=stable']
        for phase in (('engine',) if args.engine_only else ('engine', 'cdc')):
            command = base + ['--log-error=' + str(root / (phase + '.err'))]
            if phase == 'cdc':
                (plugin_dir / 'duckdb_cdc.so').symlink_to(cdc_plugin.resolve())
                command += ['--plugin-load-add=DUCKDB_CDC=duckdb_cdc.so']
            summary['commands'].append({'argv': command, 'phase': phase})
            with (root / (phase + '-console.log')).open('w') as log:
                proc = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, cwd=root, start_new_session=True)
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    raise RuntimeError(phase + ' startup exited: ' + str(proc.returncode))
                if sql('SELECT 1', required=False).returncode == 0:
                    break
                time.sleep(0.2)
            else:
                raise TimeoutError(phase + ' startup')
            check(phase + ' maturity', sql('SELECT @@plugin_maturity').stdout.strip().lower(), 'stable')
            rows = sql("SELECT UPPER(PLUGIN_NAME),PLUGIN_STATUS,UPPER(PLUGIN_MATURITY) "
                       "FROM information_schema.PLUGINS WHERE PLUGIN_LIBRARY='ha_duckdb.so'").stdout.splitlines()
            descriptors = {fields[0]: fields[1:] for fields in (row.split('\t') for row in rows)}
            check(phase + ' engine descriptors', sorted(descriptors), sorted(ENGINE_PLUGINS))
            cdc_rows = sql("SELECT PLUGIN_LIBRARY,PLUGIN_STATUS,UPPER(PLUGIN_MATURITY) "
                           "FROM information_schema.PLUGINS WHERE PLUGIN_NAME='DUCKDB_CDC'").stdout.splitlines()
            check(phase + ' CDC descriptors', cdc_rows,
                  ['duckdb_cdc.so\tACTIVE\tSTABLE'] if phase == 'cdc' else [])
            for name in sorted(ENGINE_PLUGINS):
                check(phase + ' ' + name, descriptors[name], ['ACTIVE', 'STABLE'])
            check(phase + ' Quack disabled', sql('SELECT @@global.duckdb_quack_enabled').stdout.strip(), '0')
            quack = sql("SHOW GLOBAL STATUS LIKE 'Duckdb_quack_running'").stdout.strip().split('\t')
            check(phase + ' Quack stopped', len(quack) == 2 and quack[1] in ('OFF', '0'))
            if phase == 'engine':
                sql('CREATE DATABASE package_smoke; CREATE TABLE package_smoke.t (id INT PRIMARY KEY) ENGINE=DuckDB; '
                    'INSERT INTO package_smoke.t SELECT 7')
            else:
                check('CDC disabled', sql('SELECT @@global.duckdb_cdc_enabled').stdout.strip(), '0')
                for sample in range(10):
                    values = dict(line.split('\t', 1) for line in sql("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'").stdout.splitlines())
                    values = {key.lower(): value for key, value in values.items()}
                    summary.setdefault('cdc_samples', []).append(values)
                    check('CDC stopped ' + str(sample), values.get('duckdb_cdc_state'), 'STOPPED')
                    check('CDC disconnected ' + str(sample), values.get('duckdb_cdc_source_connected'), '0')
                    check('CDC no error ' + str(sample), values.get('duckdb_cdc_error'), '')
                    time.sleep(0.2)
            check(phase + ' DuckDB persisted row', sql('SELECT id FROM package_smoke.t').stdout.strip(), '7')
            stop()
            proc = None
        summary['status'] = 'passed'
    except Exception as error:
        summary.update(status='failed', error=str(error))
    finally:
        if proc is not None:
            try:
                stop()
            except Exception as error:
                summary.update(status='failed', cleanup_error=str(error))
        for path in list(root.glob('*.err')) + list(root.glob('*-console.log')):
            bad = re.findall(r'^.*(?:fatal|got signal|segmentation fault|undefined symbol|prohibited.*maturity|'
                             r'maturity.*prohibited|\[ERROR\].*CDC|CDC.*\[ERROR\]).*$',
                             path.read_text(errors='replace'), re.IGNORECASE | re.MULTILINE)
            summary['checks'].append({'name': path.name + ' diagnostics', 'actual': bad, 'expected': []})
            if bad:
                summary['status'] = 'failed'
        (root / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
        print(json.dumps({'status': summary['status'], 'checks': len(summary['checks']),
                          'artifacts': str(root), 'error': summary.get('error')}))
    return 0 if summary['status'] == 'passed' else 1


if __name__ == '__main__':
    raise SystemExit(main())
