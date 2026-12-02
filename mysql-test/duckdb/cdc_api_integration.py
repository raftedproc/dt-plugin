import json
import os
from pathlib import Path
import traceback


def encode_snapshot(columns):
    cells = [b'N' if value is None else b'V' + value.encode('utf-8')
             for column in columns for value in column]
    return b''.join(str(len(cell)).encode('ascii') + b':' + cell for cell in cells)


def main():
    import cdc_plugin_integration as c

    try:
        probe = Path(os.environ.get('CDC_TEST_API_PROBE',
                     Path(__file__).resolve().parents[2] / 'build' / 'cdc_api_probe.so')).resolve()
        c.check('API probe exists', probe.is_file())
        c.setup()
        (c.ROOT / 'plugins' / 'cdc_api_probe.so').symlink_to(probe)
        c.SUMMARY['api_probe'] = str(probe)
        c.sql('target', "CREATE FUNCTION cdc_api_probe RETURNS STRING SONAME 'cdc_api_probe.so'")
        c.check('case-sensitive catalog fixture', c.sql('target', 'SELECT @@lower_case_table_names'), ['0'])
        c.sql('target', 'CREATE TABLE cdc_test.api_fixture(id INT PRIMARY KEY,v INT DEFAULT 7) ENGINE=DuckDB; '
              'CREATE TABLE cdc_test.`ApiMixed`(id INT PRIMARY KEY,v INT DEFAULT 7) ENGINE=DuckDB')
        golden = b"3:Vid8:VINTEGER3:VNO1:N2:Vv8:VINTEGER4:VYES4:V'7'"
        expected = encode_snapshot([('id', 'INTEGER', 'NO', None), ('v', 'INTEGER', 'YES', "'7'")])
        c.check('independent old snapshot encoder golden', expected.hex(), golden.hex())

        def call(table, folded=0, mode=0, database='cdc_test'):
            def literal(value):
                return "'" + value.replace("'", "''") + "'"
            query = ('SELECT HEX(cdc_api_probe(' + literal(database) + ',' + literal(table) + ',' +
                     str(folded) + ',' + str(mode) + '))')
            return c.sql('target', query)

        def check_text(name, table, value, folded=0, mode=0, database='cdc_test'):
            c.check(name, call(table, folded, mode, database), [value.hex().upper()] if value else [])

        check_text('native engine API ready', 'api_fixture', b'READY:1', mode=3)
        check_text('native snapshot exact bytes and exact-capacity sentinels', 'api_fixture', golden)
        check_text('native snapshot missing table is empty', 'api_missing', b'')
        check_text('native snapshot missing schema is empty', 'api_fixture', b'', database='api_missing')
        check_text('native snapshot mixed-case exact lookup', 'ApiMixed', golden)
        check_text('native snapshot case-sensitive miss', 'apimixed', b'')
        check_text('native snapshot folded lookup', 'apimixed', golden, folded=1)
        small = ('BUFFER_TOO_SMALL:1:' + str(len(golden)) + ':UNCHANGED').encode('ascii')
        check_text('native snapshot undersized buffer untouched with exact required bytes',
                   'api_fixture', small, mode=1)
        check_text('native snapshot invalid arguments return ERROR without writes',
                   'api_fixture', b'ERROR:3:UNCHANGED', folded=2, mode=2)
        c.sql('target', 'DROP FUNCTION cdc_api_probe')
        fixtures = {}
        for kind in ('legacy', 'bad'):
            name = 'cdc_api_' + kind + '_engine.so'
            path = Path(os.environ.get('CDC_TEST_API_' + kind.upper() + '_ENGINE',
                        Path(__file__).resolve().parents[2] / 'build' / name)).resolve()
            c.check(kind + ' engine fixture exists', path.is_file())
            (c.ROOT / 'plugins' / name).symlink_to(path)
            fixtures[kind] = name
            c.SUMMARY.setdefault('api_engine_fixtures', {})[kind] = str(path)
        original = list(c.COMMANDS['target'])
        before = c.snapshot('target')
        base = [arg for arg in original if not arg.startswith(('--plugin-load-add=', '--duckdb-'))]
        incompatible = 'incompatible DUCKDB engine version, API tag or descriptor'
        cases = [('missing', None, 'required DUCKDB engine plugin is unavailable'),
                 ('legacy', fixtures['legacy'], incompatible), ('bad_abi', fixtures['bad'], incompatible)]
        try:
            c.stop('target')
            for name, engine, diagnostic in cases:
                command = base + (['--plugin-load-add=DUCKDB=' + engine] if engine else [])
                command += ['--plugin-load-add=DUCKDB_CDC=duckdb_cdc.so']
                c.COMMANDS['target'] = command
                error_log = c.ROOT / 'target.err'
                offset = error_log.stat().st_size
                c.start('target')
                c.check(name + ' loader leaves SQL available', c.sql('target', 'SELECT 1'), ['1'])
                c.check(name + ' CDC not active', c.sql('target',
                        "SELECT COUNT(*) FROM information_schema.PLUGINS WHERE PLUGIN_NAME='DUCKDB_CDC' "
                        "AND PLUGIN_STATUS='ACTIVE'"), ['0'])
                c.check(name + ' no CDC worker status',
                        c.sql('target', "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"), [])
                c.check(name + ' engine descriptor', c.sql('target',
                        "SELECT PLUGIN_LIBRARY,PLUGIN_STATUS FROM information_schema.PLUGINS "
                        "WHERE PLUGIN_NAME='DUCKDB'"), [engine + '\tACTIVE'] if engine else [])
                with error_log.open('rb') as log:
                    log.seek(offset)
                    phase_log = log.read().decode('utf-8', errors='replace')
                (c.ROOT / (name + '-loader.log')).write_text(phase_log)
                c.check(name + ' precise loader diagnostic', diagnostic in phase_log)
                c.stop('target')
        finally:
            c.COMMANDS['target'] = original
        c.start('target')
        c.check('valid pair restored with readable tables', c.snapshot('target'), before)
        c.check('valid pair API fixture readable',
                c.sql('target', 'SELECT COUNT(*) FROM cdc_test.api_fixture'), ['0'])
        c.check('valid pair CDC remains disabled', c.sql('target', 'SELECT @@global.duckdb_cdc_enabled'), ['0'])
        c.check('valid pair CDC stopped', c.status()['duckdb_cdc_state'], 'STOPPED')
        c.SUMMARY['status'] = 'pass'
    except BaseException:
        c.SUMMARY['status'] = 'fail'
        c.SUMMARY['error'] = traceback.format_exc()
        print(c.SUMMARY['error'], flush=True)
    finally:
        for node in reversed(list(c.SERVERS)):
            try:
                c.stop(node)
            except BaseException:
                c.SUMMARY['status'] = 'fail'
                c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
        for handle in c.HANDLES:
            try:
                handle.close()
            except BaseException:
                c.SUMMARY['status'] = 'fail'
                c.SUMMARY.setdefault('cleanup_errors', []).append(traceback.format_exc())
        (c.ROOT / 'api-summary.json').write_text(json.dumps(c.SUMMARY, indent=2) + '\n')
        print(json.dumps({'status': c.SUMMARY['status'], 'checks': len(c.SUMMARY['checks']),
                          'artifacts': str(c.ROOT)}), flush=True)
    return 0 if c.SUMMARY['status'] == 'pass' else 1


if __name__ == '__main__':
    raise SystemExit(main())
