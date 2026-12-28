import json
import sys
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


SCENARIOS = {'names': names}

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
