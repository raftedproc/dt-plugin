import argparse
import configparser
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile
import tempfile


RELEASE = 'v1.0.19-1'
ASSET = 'mydumper_1.0.19-1.noble_amd64.deb'
PACKAGE_SHA256 = '067ac512ae2db2a888e8cc9755adfb817976d041f0daee3d480e1f7002dd4fba'
IDENTIFIER = re.compile(r'[A-Za-z_][A-Za-z0-9_$]{0,63}\Z')
RESERVED = {'mysql', 'information_schema', 'performance_schema', 'sys', '_duckdb_cdc'}
CONNECTION_KEYS = {'host', 'port', 'socket', 'user', 'password', 'ssl-ca', 'ssl-cert', 'ssl-key'}
PROFILE = {'enabled': 'OFF', 'apply-hold': 'OFF', 'inject-workers': '1', 'apply-pipeline': 'OFF',
           'apply-accumulate': 'OFF', 'native-decode': 'OFF', 'checkpoint-wal-bytes': '0',
           'vacuum-every': '0', 'vacuum-swap': 'OFF', 'vacuum-online': 'OFF', 'reader-max-tps': '0'}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def identifier(value):
    require(bool(IDENTIFIER.fullmatch(value)), 'Unsupported identifier: ' + repr(value))
    return '`' + value + '`'


def literal(value):
    return "X'" + value.encode('utf-8').hex() + "'"


def option(value):
    require(not any(c in str(value) for c in '\n\r\x00'), 'Multiline/NUL option value')
    return '"' + str(value).replace('\\', '\\\\').replace('"', '\\"') + '"'


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def dump_files(directory):
    result = {}
    for path in sorted(Path(directory).iterdir()):
        require(path.is_file() and not path.is_symlink(), 'Unexpected snapshot entry: ' + path.name)
        result[path.name] = digest(path)
    return result


def private_write(path, content):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as stream:
        stream.write(content)


def read_connection(path):
    path = Path(path)
    info = path.stat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and not info.st_mode & 0o077,
            'Connection config must be owned by this user and private (0600): ' + str(path))
    config = configparser.ConfigParser(interpolation=None)
    try:
        config.read_string(path.read_text())
    except configparser.Error:
        raise RuntimeError('Invalid connection configuration: ' + str(path)) from None
    require(config.sections() == ['client'] and not config.defaults(), 'Expected only a [client] section')
    values = dict(config['client'])
    require(not set(values) - CONNECTION_KEYS, 'Unsupported connection option')
    require(bool(values.get('user')), 'Connection user is required')
    for value in values.values():
        option(value)
    if values.get('socket'):
        require(not values.get('host') and not values.get('port'), 'Choose socket or host/port')
    else:
        require(bool(values.get('host')) and bool(values.get('ssl-ca')), 'TCP requires host and ssl-ca')
        require(1 <= int(values.get('port', '3306')) <= 65535, 'Invalid TCP port')
    return values


class Client:
    def __init__(self, values, directory):
        self.values = values
        self.directory = directory

    def config(self, section):
        values = dict(self.values)
        values['protocol'] = 'socket' if values.get('socket') else 'tcp'
        extra = {}
        if not values.get('socket'):
            if section == 'client':
                values['ssl-verify-server-cert'] = 'true'
            else:
                extra = {'ssl-mode': 'VERIFY_IDENTITY'}
                for old, new in (('ssl-ca', 'ca'), ('ssl-cert', 'cert'), ('ssl-key', 'key')):
                    if old in values:
                        extra[new] = values.pop(old)
        text = '[client]\n' + ''.join(k + '=' + option(v) + '\n' for k, v in values.items())
        if extra:
            text += '[' + section + ']\n' + ''.join(k + '=' + v + '\n' for k, v in extra.items())
        return text

    @contextlib.contextmanager
    def defaults(self, section):
        with tempfile.TemporaryDirectory(prefix='credentials-', dir=self.directory) as directory:
            path = Path(directory) / 'connection.cnf'
            private_write(path, self.config(section))
            yield path

    def query(self, sql):
        with self.defaults('client') as path:
            result = subprocess.run(['mariadb', '--defaults-file=' + str(path), '--batch', '--raw',
                                     '--skip-column-names', '--skip-reconnect',
                                     '--default-character-set=utf8mb4'], input=sql, text=True,
                                    capture_output=True, timeout=120)
        require(result.returncode == 0, 'MariaDB query failed: ' + result.stderr.strip())
        return [line.split('\t') for line in result.stdout.splitlines()]


def tools(directory, package):
    directory, package = Path(directory).resolve(), Path(package).resolve()
    require(digest(package) == PACKAGE_SHA256, 'GitHub release package SHA256 mismatch')
    expected = {}
    process = subprocess.Popen(['dpkg-deb', '--fsys-tarfile', str(package)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=process.stdout, mode='r|') as archive:
            for member in archive:
                name = member.name.removeprefix('./')
                if name in ('usr/bin/mydumper', 'usr/bin/myloader'):
                    expected[Path(name).name] = hashlib.file_digest(archive.extractfile(member), 'sha256').hexdigest()
        require(process.wait() == 0, 'Cannot inspect release package')
    finally:
        process.stdout.close()
        if process.poll() is None:
            process.kill()
            process.wait()
    require(set(expected) == {'mydumper', 'myloader'}, 'Release must contain both tools')
    versions = {}
    for name, checksum in expected.items():
        path = directory / name
        require(path.is_file() and digest(path) == checksum, name + ' does not match the pinned package')
        result = subprocess.run([str(path), '--version'], capture_output=True, text=True, timeout=10)
        require(result.returncode == 0 and RELEASE in result.stdout, 'Unexpected ' + name + ' version')
        versions[name] = result.stdout.strip()
    return {'release': RELEASE, 'asset': ASSET, 'sha256': PACKAGE_SHA256, 'versions': versions}


def metadata(path, database, names):
    config = configparser.ConfigParser(interpolation=None)
    blocks, lines = 0, []
    for line in Path(path).read_text().splitlines():
        if line.strip() == '[config]':
            blocks += 1
            line = '[config_' + str(blocks) + ']'
        lines.append(line)
    config.read_string('\n'.join(lines))
    sections = [name for name in ('source', 'master') if config.has_section(name)]
    require(len(sections) == 1, 'Expected exactly one source binlog coordinates section')
    section = config[sections[0]]
    filename = section.get('source_log_file', section.get('file', '')).strip().strip('"')
    position = section.get('source_log_pos', section.get('position', '')).strip().strip('"')
    require(bool(re.fullmatch(r'[A-Za-z0-9_.-]+', filename)) and position.isdecimal() and int(position) >= 4,
            'Missing or invalid snapshot binlog coordinates')
    counts = {}
    for name in names:
        key = '`' + database + '`.`' + name + '`'
        require(config.has_section(key), 'Missing table metadata: ' + name)
        count = config[key].get('rows', '')
        require(count.isdecimal(), 'Missing snapshot row count: ' + name)
        counts[name] = int(count)
    return {'file': filename, 'position': int(position)}, counts


def tokens(sql):
    pattern = re.compile(r"\s+|--[\s][^\n]*(?:\n|$)|\#[^\n]*(?:\n|$)|/\*.*?\*/|"
                         r"'(?:''|\\.|[^'\\])*'|\"(?:\"\"|\\.|[^\"\\])*\"|"
                         r'`(?:``|[^`])*`|[A-Za-z_][A-Za-z0-9_$]*|[0-9]+|[^\s]', re.S)
    result = []
    for match in pattern.finditer(sql):
        text = match.group()
        if text.isspace():
            continue
        if text.startswith(('/*', '--', '#')):
            kind = 'comment'
        elif text[0] in "'\"":
            require(len(text) >= 2 and text[-1] == text[0], 'Unterminated SQL string')
            kind = 'string'
        elif text[0] == '`':
            require(len(text) >= 2 and text[-1] == '`', 'Unterminated SQL identifier')
            kind = 'identifier'
        else:
            kind = 'word' if text[0].isalpha() or text[0] == '_' else 'symbol'
        result.append((text, match.start(), match.end(), kind))
    return result


def transform_schema(sql, database, table):
    statements, current = [], []
    for token in tokens(sql):
        if token[0] == ';' and token[3] == 'symbol':
            statements.append(current)
            current = []
        else:
            current.append(token)
    statements.append(current)
    creates = []
    for statement in statements:
        code = [token for token in statement if token[3] != 'comment']
        if not code:
            continue
        if code[0][0].upper() == 'SET':
            continue
        require([token[0].upper() for token in code[:2]] == ['CREATE', 'TABLE'],
                'Only CREATE TABLE is allowed in schema files')
        require(not any(token[0].startswith(('/*!', '/*M!')) for token in statement),
                'Executable comments inside CREATE TABLE require manual review')
        words = {token[0].upper() for token in code if token[3] == 'word'}
        require(not words & {'FOREIGN', 'UNIQUE', 'GENERATED', 'REFERENCES', 'CHECK', 'PARTITION',
                             'TABLESPACE', 'FULLTEXT', 'SPATIAL', 'VIRTUAL', 'STORED', 'SYSTEM'},
                'Unsupported schema construct in ' + table)
        offset = 2
        if [token[0].upper() for token in code[offset:offset + 3]] == ['IF', 'NOT', 'EXISTS']:
            offset += 3
        def unquote(token):
            return token[0][1:-1].replace('``', '`') if token[3] == 'identifier' else token[0]
        actual = unquote(code[offset])
        offset += 1
        if code[offset][0] == '.':
            require(actual == database, 'Schema database mismatch')
            actual = unquote(code[offset + 1])
            offset += 2
        require(actual == table and code[offset][0] == '(', 'Schema table mismatch')
        depth, engine = 0, []
        for index in range(offset, len(code)):
            token = code[index]
            if token[3] in ('word', 'symbol'):
                if token[0] == '(':
                    depth += 1
                elif token[0] == ')':
                    depth -= 1
                elif not depth and token[3] == 'word' and token[0].upper() == 'ENGINE':
                    require(index + 2 < len(code) and code[index + 1][0] == '=' and
                            code[index + 2][0].upper() == 'INNODB', 'Expected ENGINE=InnoDB')
                    engine.append(code[index + 2])
            require(depth >= 0, 'Invalid CREATE TABLE parentheses')
        require(depth == 0 and len(engine) == 1, 'Expected one table ENGINE option')
        start, end = engine[0][1:3]
        creates.append(sql[code[0][1]:start] + 'DuckDB' + sql[end:code[-1][2]] + ';')
    require(len(creates) == 1, 'Expected exactly one CREATE TABLE per schema file')
    return creates[0]


def columns(client, database, table):
    return client.query('SELECT HEX(COLUMN_NAME),HEX(COLUMN_TYPE),IS_NULLABLE,'
                        "IF(COLUMN_DEFAULT IS NULL,'N',CONCAT('V',HEX(COLUMN_DEFAULT))),"
                        "HEX(EXTRA),IFNULL(COLLATION_NAME,'') FROM information_schema.COLUMNS WHERE "
                        'TABLE_SCHEMA=' + literal(database) + ' AND TABLE_NAME=' + literal(table) +
                        ' ORDER BY ORDINAL_POSITION')


def primary_key(client, database, table):
    return client.query("SELECT HEX(COLUMN_NAME) FROM information_schema.STATISTICS WHERE INDEX_NAME='PRIMARY' AND "
                        'TABLE_SCHEMA=' + literal(database) + ' AND TABLE_NAME=' + literal(table) +
                        ' ORDER BY SEQ_IN_INDEX')


def inventory(client, database):
    rows = client.query('SELECT TABLE_NAME,ENGINE,TABLE_TYPE FROM information_schema.TABLES WHERE '
                        'TABLE_SCHEMA=' + literal(database) + ' ORDER BY TABLE_NAME')
    require(bool(rows), 'No source tables')
    result = {}
    for name, engine, kind in rows:
        identifier(name)
        require(engine == 'InnoDB' and kind == 'BASE TABLE', 'Source must contain only InnoDB base tables')
        shape = columns(client, database, name)
        require(bool(shape), 'Source table has no columns')
        for column in shape:
            column_type = bytes.fromhex(column[1]).decode().lower()
            extra = bytes.fromhex(column[4]).decode().lower()
            require('generated' not in extra and not column_type.startswith(('enum(', 'set(')),
                    'Unsupported source column: ' + name)
            precision = re.match(r'(?:decimal|numeric)\((\d+),', column_type)
            require(not precision or int(precision[1]) <= 38, 'DuckDB decimal precision exceeds 38')
        primary = primary_key(client, database, name)
        require(bool(primary), 'Source table requires PRIMARY KEY: ' + name)
        result[name] = {'columns': shape, 'primary': primary}
    return result


def source_status(client):
    rows = client.query('SELECT @@log_bin,@@binlog_format,@@binlog_row_image,@@binlog_checksum,'
                        '@@lower_case_table_names,@@server_id')
    require(len(rows) == 1 and rows[0][:4] == ['1', 'ROW', 'FULL', 'CRC32'], 'Source requires binlog ROW/FULL/CRC32')
    require(bool(client.values.get('host')), 'Source must use a TLS TCP connection for CDC endpoint binding')
    return {'host': client.values['host'], 'port': int(client.values.get('port', '3306')),
            'case_mode': rows[0][4], 'server_id': rows[0][5]}


def retained(client, p0):
    logs = {row[0]: int(row[1]) for row in client.query('SHOW BINARY LOGS')}
    require(p0['file'] in logs and logs[p0['file']] >= p0['position'], 'Snapshot binlog P0 is no longer available')


def target_status(client, database, tables, case_mode):
    require(client.query('SELECT @@global.duckdb_cdc_enabled,@@lower_case_table_names') == [['0', case_mode]],
            'Target requires CDC OFF and matching lower_case_table_names')
    require(client.query("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'") == [['Duckdb_cdc_state', 'STOPPED']],
            'Target CDC must be STOPPED')
    for name in ('checkpoints', 'ddl_intents', 'ddl_recovery'):
        exists = client.query('SELECT COUNT(*) FROM information_schema.TABLES WHERE '
                              "TABLE_SCHEMA='_duckdb_cdc' AND TABLE_NAME=" + literal(name))
        require(exists == [['0']] or client.query('SELECT COUNT(*) FROM `_duckdb_cdc`.' + identifier(name)) == [['0']],
                'Existing CDC state requires manual reconciliation: ' + name)
    existing = {row[0]: row[1] for row in client.query('SELECT TABLE_NAME,ENGINE FROM information_schema.TABLES WHERE '
                                                     'TABLE_SCHEMA=' + literal(database))}
    require(not set(existing) - set(tables), 'Unexpected target tables in bootstrap database')
    for name in existing:
        require(existing[name].upper() == 'DUCKDB', 'Existing target table is not DuckDB: ' + name)
        require(client.query('SELECT COUNT(*) FROM ' + identifier(database) + '.' + identifier(name)) == [['0']],
                'Target table must be empty: ' + name)
        require(columns(client, database, name) == tables[name]['columns'], 'Existing target schema mismatch: ' + name)
        require(primary_key(client, database, name) == tables[name]['primary'], 'Existing target PRIMARY KEY mismatch: ' + name)
    return existing


def run_tool(path, client, section, arguments, logfile):
    with client.defaults(section) as defaults, \
            os.fdopen(os.open(logfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as log:
        result = subprocess.run([str(path), '--defaults-file=' + str(defaults)] + arguments,
                                stdout=log, stderr=subprocess.STDOUT)
    require(result.returncode == 0, section + ' failed; see ' + str(logfile))


def save_manifest(work, manifest):
    path = work / 'manifest.json.new'
    private_write(path, json.dumps(manifest, indent=2) + '\n')
    os.replace(path, work / 'manifest.json')


def run(args):
    identifier(args.database)
    require(args.database.lower() not in RESERVED, 'Reserved bootstrap database')
    require(args.ddl_frozen, 'Confirm source DDL freeze with --ddl-frozen')
    require(2 <= args.threads <= 64 and args.rows > 0, 'Invalid dump/load thread or chunk count')
    require(args.min_free_gib >= 1, 'Minimum free disk space must be at least 1 GiB')
    work = args.work_dir.resolve()
    if args.action == 'dump':
        work.mkdir(mode=0o700)
    require(work.is_dir() and work.stat().st_uid == os.geteuid() and not work.stat().st_mode & 0o077,
            'Work directory must be owned and private (0700)')
    with (work / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        tool_info = tools(args.tools_dir, args.tools_package)
        source = Client(read_connection(args.source_config), work)
        target = Client(read_connection(args.target_config), work)
        source_info = source_status(source)
        require(os.statvfs(work).f_bavail * os.statvfs(work).f_frsize >= args.min_free_gib * 1024 ** 3,
                'Insufficient free disk space for bootstrap')
        manifest = None
        try:
            if args.action == 'dump':
                tables = inventory(source, args.database)
                target_status(target, args.database, tables, source_info['case_mode'])
                manifest = {'state': 'dumping', 'database': args.database, 'tools': tool_info,
                            'source': source_info, 'tables': tables}
                save_manifest(work, manifest)
                run_tool(args.tools_dir / 'mydumper', source, 'mydumper', [
                    '--database=' + args.database, '--outputdir=' + str(work / 'dump'),
                    '--threads=' + str(args.threads), '--rows=' + str(args.rows),
                    '--sync-thread-lock-mode=FTWRL', '--trx-tables', '--source-data=0',
                    '--format=INSERT', '--complete-insert', '--hex-blob', '--tz-utc',
                    '--set-names=utf8mb4', '--no-views', '--verbose=2'], work / 'mydumper.log')
                require(not (work / 'dump/metadata.partial').exists(), 'Incomplete snapshot metadata')
                p0, counts = metadata(work / 'dump/metadata', args.database, tables)
                require(inventory(source, args.database) == tables, 'Source schema changed during dump')
                retained(source, p0)
                manifest['p0'] = p0
                for name, table in tables.items():
                    schema = work / 'dump' / (args.database + '.' + name + '-schema.sql')
                    transform_schema(schema.read_text(), args.database, name)
                    table['rows'] = counts[name]
                manifest.update(state='dumped', files=dump_files(work / 'dump'))
            else:
                manifest = json.loads((work / 'manifest.json').read_text())
                require(manifest['state'] == 'dumped', 'Only a completed, not previously loaded dump can be loaded')
                require(manifest['database'] == args.database and manifest['source'] == source_info and
                        manifest['tools'] == tool_info, 'Bootstrap source/database/tools changed')
                require(dump_files(work / 'dump') == manifest['files'], 'Snapshot files changed since dump')
                retained(source, manifest['p0'])
                tables = manifest['tables']
                require(inventory(source, args.database) == {name: {k: v for k, v in table.items() if k != 'rows'}
                                                             for name, table in tables.items()}, 'Source schema drift')
                existing = target_status(target, args.database, tables, source_info['case_mode'])
                require(args.spool_directory and args.spool_directory.is_absolute(), 'Provide absolute --spool-directory on target')
                stream = args.stream or args.database + '-bootstrap'
                require(bool(re.fullmatch(r'[A-Za-z0-9_.-]{1,255}', stream)), 'Invalid stream name')
                schemas = {name: transform_schema((work / 'dump' / (args.database + '.' + name + '-schema.sql')).read_text(),
                                                 args.database, name) for name in tables}
                manifest['state'] = 'loading'
                save_manifest(work, manifest)
                target.query('CREATE DATABASE IF NOT EXISTS ' + identifier(args.database))
                for name, ddl in schemas.items():
                    if name not in existing:
                        target.query("SET SESSION sql_mode='NO_ENGINE_SUBSTITUTION'; USE " + identifier(args.database) + '; ' + ddl)
                    require(columns(target, args.database, name) == tables[name]['columns'], 'Created schema mismatch: ' + name)
                    require(primary_key(target, args.database, name) == tables[name]['primary'], 'Created PRIMARY KEY mismatch: ' + name)
                run_tool(args.tools_dir / 'myloader', target, 'myloader', [
                    '--directory=' + str(work / 'dump'), '--threads=' + str(args.threads),
                    '--no-schemas', '--skip-create-database', '--skip-triggers', '--skip-post',
                    '--skip-indexes', '--skip-constraints', '--source-data=0', '--checksum=skip',
                    '--drop-table=NONE', '--queries-per-transaction=10', '--max-transaction-size=64',
                    '--set-names=utf8mb4', '--verbose=2'], work / 'myloader.log')
                require(target.query('SELECT @@global.duckdb_cdc_enabled') == [['0']], 'CDC was enabled during restore')
                for name, table in tables.items():
                    require(target.query('SELECT COUNT(*) FROM ' + identifier(args.database) + '.' + identifier(name)) ==
                            [[str(table['rows'])]], 'Restored row count mismatch: ' + name)
                retained(source, manifest['p0'])
                values = {'source-host': source_info['host'], 'source-port': source_info['port'],
                          'source-file': manifest['p0']['file'], 'source-position': manifest['p0']['position'],
                          'include-tables': args.database + '.*', 'stream': stream,
                          'spool-directory': str(args.spool_directory), **PROFILE}
                private_write(work / 'cdc-bootstrap.cnf', '[mariadbd]\n' + ''.join(
                    'duckdb-cdc-' + key + '=' + option(value) + '\n' for key, value in values.items()))
                manifest.update(state='loaded', stream=stream, spool_directory=str(args.spool_directory))
            save_manifest(work, manifest)
        except BaseException:
            if manifest and manifest.get('state') in ('dumping', 'loading'):
                manifest['state'] = 'failed_' + manifest['state']
                save_manifest(work, manifest)
            raise
        return manifest


def main():
    parser = argparse.ArgumentParser(description='Create and load a new CDC snapshot; never reset data or start CDC.')
    parser.add_argument('action', choices=('dump', 'load'))
    parser.add_argument('--source-config', type=Path, required=True)
    parser.add_argument('--target-config', type=Path, required=True)
    parser.add_argument('--tools-dir', type=Path, required=True)
    parser.add_argument('--tools-package', type=Path, required=True)
    parser.add_argument('--database', required=True)
    parser.add_argument('--work-dir', type=Path, required=True)
    parser.add_argument('--ddl-frozen', action='store_true')
    parser.add_argument('--threads', type=int, default=4)
    parser.add_argument('--rows', type=int, default=100000)
    parser.add_argument('--min-free-gib', type=int, default=1)
    parser.add_argument('--spool-directory', type=Path)
    parser.add_argument('--stream')
    args = parser.parse_args()
    try:
        result = run(args)
    except (RuntimeError, OSError, ValueError, KeyError, IndexError, configparser.Error, subprocess.SubprocessError) as error:
        parser.exit(1, 'Bootstrap stopped: ' + str(error) + '\n')
    print(json.dumps({'state': result['state'], 'p0': result['p0'], 'work_dir': str(args.work_dir.resolve())}))


if __name__ == '__main__':
    main()
