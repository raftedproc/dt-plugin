# Enabling DT on a MariaDB target with DuckDB

Instructions for the current implementation of the separate engine/plugin version `2.0.1-3` (plugin API 10). Both descriptors have maturity STABLE; this does not lift the limitations listed below and does not mean full release/SDK acceptance. The plugin is not a built-in MariaDB applier.

## 1. What must be installed

The target needs two separate packages: the DuckDB engine (`ha_duckdb.so`) and the data transfer plugin (DT, `duckdb_cdc.so`), of exactly the same version and built for the matching MariaDB plugin SDK/server version. The current shared version is `2.0.1-3` from `VERSIONS`. Native DEB/RPM dependencies require the exact engine pair; for TGZ, check the installed `duckdb-cdc-pair.txt` and the server/SDK match by hand.

The engine contains no DT descriptor and does not depend on Connector/C. By default `build.sh` builds both projects independently (`--cdc OFF` or `DUCKDB_CDC=OFF` builds only the engine). A direct engine build does not build DT; the root `-DDUCKDB_CDC=OFF` only turns off the extra DT packaging through CPack. Separate DT build: `cmake -S cdc -B build-cdc` and `cmake --build build-cdc -j 4`, without DuckDB backend dependencies.

The standard packaged `duckdb.cnf` loads the engine and the SQL functions by name, but not DT; `run_in_duckdb()` stays OFF. The file does not set `plugin-maturity` and does not relax the server policy. The engine and DT are declared `stable`; the operator config below explicitly uses the `stable` policy. The DT package installs only the inactive `duckdb-cdc.cnf.example`: installing both packages does not turn on the daemon or the runtime. Loading requires the separate protected operator config below.

DT does not need `CHANGE MASTER` or `START SLAVE`. Do not run the built-in MariaDB applier and DT writing to the same target tables at the same time.

The examples below use these placeholder values:

| Parameter | Example |
|---|---|
| Source hostname | `oltp-primary.example.net` |
| Source TCP port | `3306` |
| Target address as seen by the source | `192.0.2.20` |
| Transferred database | `app` |
| DT stream | `app-main` |
| Unique server ID of the reader | `112405` |

Replace the addresses, names, paths and all placeholders with your own values.

## 2. Prepare the OLTP source

The source must provide a MariaDB binary log with these settings:

```ini
[mariadbd]
server-id=101
log-bin=source-bin
binlog-format=ROW
binlog-row-image=FULL
binlog-checksum=CRC32
```

Apply changes on the source with its usual administrative procedure. Make sure the writing sessions also use the required format: changing global defaults does not automatically reconfigure all existing sessions.

To check:

```sql
SELECT @@global.log_bin, @@global.server_id,
       @@global.binlog_format, @@global.binlog_row_image,
       @@global.binlog_checksum, @@global.log_bin_compress;
```

TLS must be configured on the source. The name `oltp-primary.example.net` must match the server certificate; the CA must be trusted by the target. Do not turn off certificate verification: the reader requires TLS, certificate verification and an established TLS cipher.

Create a separate account limited to the real address of the target:

```sql
CREATE USER 'duckdb_cdc'@'192.0.2.20'
  IDENTIFIED VIA mysql_native_password
  USING PASSWORD('REPLACE_WITH_STRONG_PASSWORD')
  REQUIRE SSL;

GRANT REPLICATION SLAVE ON *.*
  TO 'duckdb_cdc'@'192.0.2.20';
```

The account also needs to see the foreign keys of the transferred tables (see [Foreign keys](#foreign-keys)). `REFERENCES` shows table definitions and gives no access to the rows. Run it for every transferred database and every database that their foreign keys point to:

```sql
GRANT REFERENCES ON `app`.* TO 'duckdb_cdc'@'192.0.2.20';
```

If the version that transfers the changes now stops at `GRANT`, run `SET SESSION sql_log_bin=0` in that session first.

The current reader allows exactly `mysql_native_password`. These are privileges for reading the binary log, not for a separate snapshot export. Do not store the real password in shared scripts, shell history or the repository.

Binary log retention must cover the bootstrap time and any possible DT downtime or lag. The async reader does not tell the source that the binary log can already be deleted. Do not purge needed files or run RESET MASTER while a stream is active.

## 3. Prepare the initial snapshot — required before enabling

There is no built-in initial load inside the daemon. The external `cdc/bootstrap.py` runs a consistent mydumper dump and a data-only myloader restore; instructions and limitations for sysbench are in the [initial snapshot runbook](dt-sysbench-bootstrap.md). It does not restart the server, does not enable the data transfer and does not reset an old stream. The manual workflow without Python for any supported database/set of tables is in the [mydumper snapshot runbook](dt-mydumper-snapshot.md). The bootstrap procedure must provide:

1. A consistent initial schema and rows on the target.
2. User tables on the target with `ENGINE=DuckDB` and a PRIMARY KEY.
3. The source file/position that match exactly this snapshot.

You cannot take the current `SHOW MASTER STATUS` after an arbitrary data copy and treat it as the starting position: changes between the copy and that position can be lost or applied twice.

Database/table names and column definitions must match the supported DT mapping source → DuckDB. Do not blindly replace ENGINE as text in arbitrary source DDL.

The target must have no independent writers and no DDL on the transferred tables. For now this is an operating contract and a matter of access rights, not a separate engine-level lock. Give analytical users only the read privileges they need.

## 4. Add a protected config on the target

Keep the standard packaged `duckdb.cnf`. Create an additional file that is read after it, for example:

- DEB: `/etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf`;
- RPM: `/etc/my.cnf.d/z90-duckdb-cdc.cnf`;
- TGZ: in the `etc/my.cnf.d` that the installed server prefix actually includes.

Check that the chosen directory is included in the server configuration. The file with the password must be readable only by the administrator and the MariaDB service, for example root/the service group with mode `0640`. The CA and the client private key must also have correct permissions.

The template below must not be used without replacing the placeholders. In particular, `SOURCE_SNAPSHOT_POSITION` must become the integer obtained from the bootstrap, not an arbitrarily chosen position.

```ini
[mariadbd]
plugin-maturity=stable
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so

duckdb-dml-in-batch=ON
duckdb-ignore-pk=ON
duckdb-cdc-enabled=OFF

duckdb-cdc-source-host=oltp-primary.example.net
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="REPLACE_IN_PROTECTED_CONFIG"
duckdb-cdc-source-tls-ca=/etc/mysql/tls/source-ca.pem

duckdb-cdc-server-id=112405
duckdb-cdc-database=app
duckdb-cdc-stream=app-main

duckdb-cdc-source-file=SOURCE_SNAPSHOT_BINLOG_FILE
duckdb-cdc-source-position=SOURCE_SNAPSHOT_POSITION

duckdb-cdc-spool-directory=/var/lib/mysql/duckdb_cdc
duckdb-cdc-spool-bytes=1073741824
duckdb-cdc-spool-group-timeout-ms=1000
duckdb-cdc-spool-group-bytes=4194304

duckdb-cdc-batch-timeout-ms=1000
duckdb-cdc-batch-bytes=4194304
```

Rows that DT cannot write directly are sent to the target as SQL, one `BINLOG` statement for all rows of one statement of the source; the plugin divides a statement that is too large between its row events. Such SQL is about a third larger than the events, and an UPDATE includes both the old and the new row. If one row event alone is too large, the data transfer stops with `too big for max_allowed_packet`; increase `max_allowed_packet` on the target (the setting applies to the whole server) and restart the transfer.

`duckdb-ignore-pk=ON` makes the engine create target tables without a primary key index in DuckDB; the tables still declare their PRIMARY KEY in MariaDB, which DT requires. Set it before the target tables are created: it does not change existing tables. With the engine default (OFF) uniqueness is checked again on the target, and by other rules than on the source: for a case- or accent-insensitive key such as `utf8mb4_spanish_ci`, `n` and `ñ` count as one key, so the data transfer stops with ERROR on rows that the source accepts. The index also slows down applying. Both compaction modes skip tables with separate indexes, including the unique expression index on collated primary keys.

In the current branch the engine and DT descriptors are marked `stable`, so loading them does not require relaxing the policy to `gamma` or `experimental`. This does not replace functional and release checks. `plugin-maturity` is a server-wide policy, not an exception for a single plugin.

Do not add the named load `DUCKDB=ha_duckdb.so` a second time: the standard config already loads the engine. DT uses its own named load, not a repeated auto-load of all descriptors in the library.

`duckdb-cdc-server-id` is required and must differ from the source server ID and from the IDs of all other readers connected to the source. The spool directory must belong to the MariaDB service, have restricted permissions and enough free space. Use the actual datadir/path of your target; do not share one spool between several streams.

If the source requires a client certificate, also set:

```ini
[mariadbd]
duckdb-cdc-source-tls-cert=/etc/mysql/tls/cdc-client-cert.pem
duckdb-cdc-source-tls-key=/etc/mysql/tls/cdc-client-key.pem
```

The password is not exposed as an SQL system variable. Connection settings, starting coordinates and the spool are set at startup; they cannot be replaced with an arbitrary SET GLOBAL while running.

### 4.1. Filtering by databases and tables

The main template above uses the legacy single-database mode. **When you first set up a stream**, to turn on filtering remove `duckdb-cdc-database=app` and add `duckdb-cdc-include-tables` to the same protected target config. The other connection settings are set as above; the snapshot and its coordinates must match the chosen tables.

An already active legacy stream cannot be switched to filtered mode by simply replacing this line: its checkpoint/spool have a different binding, and there is no automatic migration.

Compaction is not available in filtered mode: `duckdb-cdc-vacuum-swap` compacts the tables of the `duckdb-cdc-database` database, which does not exist in this mode. If `vacuum-swap`, `vacuum-every` and `checkpoint-wal-bytes` are set above zero together with `include_tables`, the plugin loads, but when the data transfer is enabled the state goes straight to ERROR with the message "compacts the tables of duckdb_cdc_database and cannot be used with include_tables"; if `checkpoint-wal-bytes` is zero, compaction simply does not start and the plugin writes a warning to the error log.

Choose **one** of the following options. These are alternative settings of one stream, not several readers running at the same time.

#### All tables of one database

```ini
[mariadbd]
duckdb-cdc-include-tables=app.*
```

All tables of `app` are selected; DML of other databases is skipped and the checkpoint advances. This differs from `duckdb-cdc-database=app`: the legacy mode does not filter other databases but stops applying on their TABLE_MAP events.

#### All tables of several databases

```ini
[mariadbd]
duckdb-cdc-include-tables=app.*,crm.*
```

All tables of `app` and `crm` are selected; DML of the other databases is not applied on the target. Both selected databases need a consistent bootstrap with one starting file/position.

#### Only the listed tables

```ini
[mariadbd]
duckdb-cdc-include-tables=app.orders,app.customers,crm.contacts
```

Only these three tables are selected. For example, DML on `app.audit_log` and `crm.history` is skipped even if these tables exist on the target.

#### Mixed allowlist: single tables and a whole database

```ini
[mariadbd]
duckdb-cdc-include-tables=app.orders,app.customers,crm.*
```

For this option:

| Source table | DML on the target |
|---|---|
| `app.orders` | Applied |
| `app.customers` | Applied |
| `app.audit_log` | Skipped |
| `crm.contacts` | Applied |
| `crm.history` | Applied |
| `other.orders` | Skipped |

Names are kept: `app.orders` on the source is applied to `app.orders` on the target, with no remapping of the database or table. If one source transaction changes `app.orders`, `app.audit_log` and `crm.contacts`, the selected changes to `app.orders` and `crm.contacts` are committed together with the checkpoint; `app.audit_log` on the target does not change. If all changes are excluded, only the checkpoint advances.

**This table describes DML, not permission to silently ignore arbitrary DDL.** The DDL and rename rules are below: unsupported SQL can stop the stream even outside the allowlist.

#### General rules and limitations

Do not set `duckdb-cdc-database` and `duckdb-cdc-include-tables` together. If include_tables is absent, the old single-database mode is kept; an explicit empty or whitespace-only value is an error, not a way to turn off the filter.

- `app.orders` selects one table, `crm.*` selects all tables of a database. New tables under `crm.*` are selected too, but their creation must go through the supported DDL path. There is no regex, exclude, column/row filtering or separate source → target name mapping. `*.*`, `app.order_*` and `app.%` are not supported.
- Rule components are unquoted names of letters (of any alphabet), digits, `_`, `$` and `-`, 1..64 characters. Spaces are allowed around CSV items, not inside names; `%` and partial `*` are forbidden, `_` is an ordinary character.
- Before enabling, load a consistent snapshot of all selected tables with the original names, column order/types and PK. The selected tables of snapshot P0 must be created on the target in advance as DuckDB tables; new ones after P0 can be created with supported CREATE TABLE. Target databases must be prepared in advance; `CREATE DATABASE` of a database in the list is repeated on the target. Excluded tables may be missing.
- The source and the target must have the same actual `lower_case_table_names`. The reader checks it before the first filtered apply and before replaying the pending DDL journal, so the source must be reachable at start/restart even when a local backlog exists. Until journal recovery finishes, metrics_ready=0 and apply_stage=RECOVERING.
- In a mixed transaction the selected changes are committed together with the checkpoint; a fully excluded transaction advances the checkpoint with no user writes. The applied/lag counters describe the processed source cursor, including skipped changes, not the number of written rows.
- These changes of tables are followed; for objects proven excluded, only the checkpoint is written, without changing the target catalog. An explicit `db.table` takes precedence over the default database of the Query event.
  - `CREATE TABLE`, also `LIKE`, `OR REPLACE` and `IF NOT EXISTS`;
  - `ALTER TABLE` that adds, drops, changes, renames or moves columns, changes defaults, the primary key, the character set to `utf8mb3`, `utf8mb4`, `ascii` or `binary` or the table comment, or renames the table. `IF EXISTS` and `IF NOT EXISTS` are kept. Changes of indexes alone and `ORDER BY` are skipped;
  - `DROP TABLE` and `RENAME TABLE`, also of several tables at once, so that a swap of an online schema change tool works;
  - `TRUNCATE TABLE`, and an ALTER that the source writes to its log in two phases;
  - `CREATE DATABASE`, and `DROP DATABASE` of a database that has no tables on the target.

  The plugin runs the statement with the `sql_mode`, the time and the time zone of the source session. A new table without a collation of its own takes the one of its database on the source; for that the source account needs `REFERENCES` on the database.
- **Everything else stops the stream, and the error names the table and the reason.** Nothing of such a statement is run on the target, and it stays in place after OFF and ON: take a new snapshot. The most likely ones:
  - partitioned tables and every partition command, system versioned tables, sequences;
  - generated, invisible and compressed columns, a `DEFAULT` computed by an expression other than the current time, a new `AUTO_INCREMENT` column, a new primary key column without values, a table left without a primary key;
  - `ALTER IGNORE`, `CREATE TABLE ... SELECT` that copies rows, `SET STATEMENT ... FOR`, `sql_mode=ORACLE`;
  - character sets other than `utf8mb3`, `utf8mb4`, `ascii` and `binary`, the types `INET4`, `INET6`, `GEOMETRY` and `VECTOR`, engines other than InnoDB and DuckDB;
  - the types `SERIAL`, `LONG` and `NCHAR`, table options such as `PAGE_COMPRESSED` and `ENCRYPTED`, `REPAIR TABLE`, `ALTER DATABASE` and temporary tables that the source logs as statements;
  - `CREATE OR REPLACE DATABASE`, and `DROP DATABASE` that would remove tables;
  - a foreign key with `CASCADE` or `SET NULL` that a statement creates or drops, and a renamed column of a table with such keys;
  - with a duckdb-engine that cannot rebuild a table with an `AUTO_INCREMENT` column, for such a table: a column added `FIRST` or `AFTER`, `MODIFY`, `CHANGE`, `RENAME COLUMN`, a new primary key, a new column with the current time as `DEFAULT`, a new `TIMESTAMP` column that has a `DEFAULT` or is `NOT NULL`, and a new date or time column with `ON UPDATE CURRENT_TIMESTAMP`. Columns added at the end, dropped columns, defaults, comments and the collation are applied. A newer duckdb-engine applies all of them;
  - a change of a table with `TIMESTAMP` columns that the source made in its system time zone, when the system time zone of the target differs and the one of the source has daylight saving time. Start the target in the same time zone;
  - names with capital letters when the source distinguishes letter case and the target does not.

  Statements about tables outside the transferred set are not limited this way, except those that could move such a table into the set. A statement that the plugin cannot read at all stops the stream even for an excluded table. The statements of the next item are skipped instead.
- **The statements below are skipped.** They are not run on the target, the stream goes on, and the error log of the target names each one and its place in the source log; of statements about accounts and of FLUSH it names only the kind. `Duckdb_cdc_skipped_ddl` counts them since the server start. Other statements that change no rows, such as statements about transferred sequences, still stop the stream.

  | Statement on the source | What it means for the target |
  |---|---|
  | GRANT, REVOKE, SET PASSWORD, SET DEFAULT ROLE, and CREATE, ALTER, DROP, RENAME of USER and ROLE | Accounts of the target are managed separately. The log shows only the kind of statement, without names or passwords. |
  | ANALYZE, OPTIMIZE, FLUSH | Nothing to do. For FLUSH the log shows only the kind of statement. |
  | CREATE, ALTER, DROP of VIEW, PROCEDURE, FUNCTION, PACKAGE | A warning in the log. If queries on the target use such an object, change it there too, otherwise they keep the old definition. `RENAME TABLE` of a view still stops the stream. |
  | CREATE, ALTER, DROP of TRIGGER and EVENT | Rows that they change on the source, also in other tables, arrive as rows. Do not create them on the target: the changes would be made twice. |
  | CREATE INDEX, DROP INDEX, and an ALTER TABLE with nothing but indexes, COMMENT, AUTO_INCREMENT, ENGINE=InnoDB, ROW_FORMAT, ALGORITHM and LOCK | Unique indexes too: the source has already checked the rows, and the engine of the target does not enforce a unique index other than the primary key. |

  Convert a table of the engines CONNECT, FEDERATED or MERGE to InnoDB only before the snapshot: its rows are not in the source log.

  An ALTER that also changes something else is handled by the rules above. REPAIR stops the stream, it can remove rows.
- Names of columns and keys may have any characters except a backslash and control characters, for example Cyrillic letters, `.` or `#`. For letters outside ASCII, also in a text `DEFAULT` or a comment, the client on the source must use UTF-8 (`SET NAMES utf8mb4`). In DDL, names of tables and databases may have only ASCII characters without `/`, `.` and `#`. Otherwise the stream stops, and the error names the reason. While a database of the target holds a table with letters outside ASCII in its name, rows are transferred, but DDL that changes a table of that database stops with "DuckDB catalog snapshot failed" with this version of the engine.
- Comments in DDL are allowed. The content of `/*! ... */` and `/*M! ... */` is read when the source runs it, by the version written in it; in statements that are skipped, only versions below 50700, as in dumps, are allowed.
- RENAME across the filter boundary is forbidden in both directions: an incoming rename does not replace a snapshot of the existing rows. Two selected names are allowed only within one database; the engine does not support cross-schema rename. Two excluded names may be in different databases.
- These source events stop the stream with ERROR:
  - an event that says that the source lost changes, for example when a statement on a non-transactional table is larger than the statement cache of the log. Take a new snapshot;
  - a crash of the source in the middle of writing a transaction to its log. The file then ends with half an event, and the source answers with error 1236. Take a new snapshot.
- A source whose log was started anew, for example with `RESET MASTER`, needs a new snapshot. The stream stops when the file with the saved name was created at another time than the one it was reading. It does not notice the new log if the file it was waiting in had been rotated to; the reader may then read from the wrong place without an error.
- **Leave `binlog_row_image=FULL` in every session of the source** and `log_bin_compress=OFF`. With compression ON the stream runs until the first compressed event and stops there, without applying anything of that transaction.
- The pending DDL journal holds the statement and the settings of the source session, and is checked again against the same filter during recovery. A DDL that ran without a durable completion marker is recognized when the changed table has exactly the definition that the statement gives; a rename of columns that leaves the same definition, or a table that something else changed, stays in ERROR and needs manual reconciliation of the catalogs. `CREATE IF NOT EXISTS` does not fix schemas that already diverged; a PK and a consistent bootstrap remain required.
- SAVEPOINT and ROLLBACK TO SAVEPOINT inside a transaction are supported: rows that the source rolled back are not applied. If one transaction uses the same savepoint name at two places and the source logs a ROLLBACK TO it, the log does not say which one is meant (one of them can come from a stored function, or be released before the name is used again, which the log does not record), and the stream stops with ERROR. It also stops when a stored function rolls back to its own savepoint and then changes rows again, and when the source received the transaction from another server: a table can be non-transactional there, and its rows stay. A `server_id` changed on the running source looks the same until its log rotates and the sessions connect again. In all these cases the error names the savepoint; OFF and ON meet the same transaction again, so take a new snapshot. A transaction that ends in a full ROLLBACK does not stop the stream. The source logs such a rollback only when the transaction also changed a non-transactional or temporary table. One case is not noticed: a source that was a copy of another server and later got its own old transactions back, with rows of a non-transactional table in them.
- The list is immutable for a stream. Reordering, duplicates and exact rules under an already given `db.*` are allowed, but a change in the actual selected set blocks resume with an identity mismatch. Do not work around it by deleting metadata/spool or by a new stream without a consistent bootstrap.
- The new scope is bound by SHA256 to the checkpoint/spool; the legacy column `source_database` is empty in a filtered checkpoint. There is no automatic migration of an old single-database stream.
- Filtering happens after durable capture: the raw spool also contains excluded data. It does not reduce upstream traffic and is not a security boundary.

Keep the DT runtime OFF until the bootstrap and the settings are checked.

### Foreign keys

InnoDB removes and changes child rows by itself for `ON DELETE` and `ON UPDATE` with `CASCADE` or `SET NULL`, and does not log these changes. The plugin repeats them on the target, in the same transaction as the parent row:

- at the first start of a stream it reads the foreign keys from the source, as they are at that moment, and stores them in `_duckdb_cdc.foreign_keys`; `RENAME`, `DROP` and `ALTER` from the source keep the stored copy current;
- a transaction that deletes parent rows or changes their key is applied outside the staged apply, so it is much slower than an ordinary one. Delete statements on parent rows are joined into few statements only while no other statement between them writes to a referencing table, and never for parents of an `ON DELETE SET NULL` key; a parent delete that is applied on its own takes tens of milliseconds. Where the source has foreign keys, other transactions take a few percent more CPU, small ones next to parent changes about 15% more. A change of keys is one statement on each referencing table for every statement of the source, and one for every key when the referencing column is in the primary key and the keys move onto each other;
- a key that refers to a table which does not exist on the source, made with `foreign_key_checks=0`, has no cascades and is ignored;
- create the target tables without foreign keys: the target does not need them for this.

The data transfer stops with ERROR and names the table instead of leaving different rows when it cannot repeat a cascade exactly:

- the source account does not see the foreign keys of a transferred table; `SELECT` alone is not enough. The same holds for tables of other databases that the cascade goes through. Add the `REFERENCES` privilege above and enable the data transfer again. A privilege on single tables is not enough for a transferred database. If the error stays and names one table, grant it on that table too;
- a table with such foreign keys was renamed, dropped or created on the source after the snapshot and before the foreign keys were read. Child rows may already be missing or left over: take a new snapshot. To avoid this, enable the data transfer soon after the snapshot, and before an upgrade let the target catch up. One case is not noticed: a table that was renamed in that period to a name that a `DENY` hides from the account;
- a parent table outside the allowlist was replaced by another table;
- at the first start, a cascade through a parent outside the allowlist is still waiting among older changes: its columns cannot be checked. Include the parent in a new snapshot, or take a fresh snapshot and start the transfer before writes resume;
- rows refer to the changed table through a key that is not an integer, `DATE`, `DECIMAL`, `BINARY`/`VARBINARY` or `CHAR`/`VARCHAR` with printable ASCII values; `ON UPDATE` does not work for text keys. A text key also needs the character set `utf8mb3`, `utf8mb4` or `ascii` and a `general`, `unicode` or `uca1400` collation without a language, or a `_bin` one, with the same letter-case rule on both sides. NO PAD collations are not supported;
- such a transaction, or a large one, holds text beyond ASCII from a `latin1` column or another character set than `utf8mb3`, `utf8mb4` or `ascii` that is not converted, because the target column is not `utf8mb4` or the definition on the source could not be read (section 8); ASCII text and converted text pass;
- such a transaction, or a large one, changes a table where a target column has another type than the source column, other than a wider integer or a longer string;
- a table that a key refers to, and that did not exist when the keys were read, is created;
- the cascade goes through a table that is not transferred and on to transferred ones, or the columns of a parent table outside the allowlist have changed;
- a key changed by a cascade is itself referenced with `ON UPDATE CASCADE` or `SET NULL`;
- one statement deletes a parent row and also writes matching rows into the child table, for example from a trigger, or a `REPLACE` of rows that have children in a table that refers to itself.

`SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_cascades'` tells whether tables with cascading foreign keys can be trusted:

| Value | Meaning |
|---|---|
| `COMPLETE` | Cascades have been repeated since the first change of this stream, or the source has no such keys. After a first start with a backlog this is certain once the target has caught up. |
| `PARTIAL` | A part of the stream was applied without repeating them, by an older version or with `duckdb_cdc_cascades=OFF`. Rows that the source deleted may remain. The plugin does not repair them: take a new snapshot and start a new stream. |
| `OFF` | Cascades are not repeated. |
| `UNKNOWN` | The foreign keys have not been read yet, or changes made before they were read are still being applied. |

`COMPLETE` does not cover a temporary return to an older plugin version: after that take a new snapshot too.

`duckdb_cdc_cascades=OFF` returns the old behavior: child rows stay on the target, and queries over them give wrong results.

## 5. Restart the target and check loading

After preparing the config, schedule a restart of the target in the usual way for this installation. DT is left OFF so that the bootstrap and the settings can be checked first.

```sql
SELECT @@plugin_maturity;

SELECT PLUGIN_NAME, PLUGIN_TYPE, PLUGIN_STATUS, PLUGIN_MATURITY
FROM information_schema.PLUGINS
WHERE PLUGIN_NAME IN ('DUCKDB', 'DUCKDB_CDC');

SELECT @@global.duckdb_cdc_enabled;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state';
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error';
```

Expected:

- server policy `stable` from the operator config above;
- DUCKDB is an ACTIVE storage engine with maturity Stable;
- DUCKDB_CDC is an ACTIVE daemon with maturity Stable;
- `duckdb_cdc_enabled=0`, state STOPPED, empty error.

ACTIVE in information_schema.PLUGINS means the plugin is loaded, not that the data transfer is running. Before the first enable, `_duckdb_cdc.checkpoints` may not exist yet.

## 6. Enable applying

Only after checking the snapshot and its matching coordinates:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;

SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
SELECT * FROM _duckdb_cdc.checkpoints;
```

Check again later, not right after SET: initialization and connection run asynchronously, and the checkpoint appears after the applier initializes.

Main indicators:

| Indicator | Meaning |
|---|---|
| `Duckdb_cdc_state`, `Duckdb_cdc_error` | State and reason for stopping |
| `Duckdb_cdc_source_connected` | Whether a source connection is open |
| `Duckdb_cdc_received_file/position` | Durable received coordinates |
| `Duckdb_cdc_applied_file/position` | Applied coordinates |
| `Duckdb_cdc_pending_records/bytes` | Known unapplied queue |
| `Duckdb_cdc_buffered_records/bytes` | RAM buffer, not yet in the durable spool |
| `Duckdb_cdc_spool_index_bytes`, `Duckdb_cdc_spool_records` | In-RAM spool index: the cost of one index entry for each queue record, outside the `duckdb_cdc_spool_bytes` budget. It does not shrink until the segment rotates, so it can be high when `Duckdb_cdc_spool_bytes` is small |
| `Duckdb_cdc_apply_lag_seconds` | Approximate delay based on known events |
| `Duckdb_cdc_apply_stage` | Current applier stage; `LOCK_WAIT` means applying waits and tries again: for a lock held by another session, for memory or temporary space, after a write conflict or an index change (section 6.2) |
| `Duckdb_cdc_apply_lock_waits`, `Duckdb_cdc_apply_lock_retries`, `Duckdb_cdc_apply_lock_wait_us` | Number of waits (for locks and the other cases of section 6.2), number of failed attempts (including the first) and total wait time since server start |
| `Duckdb_cdc_apply_lock_waiting_since` | Unix time at which the present wait began, 0 when applying does not wait. After 10 minutes of waiting the state is ERROR (section 6.2) |

Lag does not guarantee the exact distance to the current source head; UNKNOWN is expected when there is no connection. Equal received/applied values alone do not prove that the current source head has been reached.

### 6.1. Data path and apply speed

```
 source MariaDB: binary log (ROW, FULL, CRC32)
      |  TLS
      v
 reader -> group in RAM -> fsync -> spool (files in spool-directory)
                                      |
      read-ahead: a second thread reads and checks the CRC32 of
      the next full batch in advance while the current one is applied
                                      |
                                      v
 applier: decodes row events, counts rows, puts them into the stage
          (in memory; a table is checked once until the next DDL;
           a table with an unsupported column type goes through BINLOG)
                                      |
                                      v
 committer: BEGIN, merge stage into tables, position, COMMIT
            (meanwhile the applier already prepares the stage of the
             next batch; the engine gives the plugin a stage report:
             merge, flush and clear times and the row count)
                                      |
                                      v
 DuckDB: transferred tables + _duckdb_cdc.checkpoints
```

The stage is the rows of a batch that the engine holds until the merge. The merge moves them into the tables inside the committer's transaction.

The applier sees only records already flushed to the spool on disk. The batch rows and the position are committed in one DuckDB transaction, so after a crash or rollback everything after the last position is repeated from the spool and is not applied twice.

When the target catches up with a backlog, the bottleneck is the single applier thread. In this version part of its work is taken off it:

- the next full batch is read from the spool by a second thread while the current one is applied; this uses up to another batch of memory (`duckdb_cdc_batch_bytes`, at most a quarter of `duckdb_cdc_spool_bytes`). A transaction larger than that limit is applied alone and is read on the apply thread without read-ahead, so it does not add a second copy of itself in memory;
- rows for the counters are counted while the events are decoded, without a second pass;
- on arm64 Linux the CRC32 of the spool and of the source events is computed with CPU instructions; the result is the same as zlib, so the spool format does not change;
- a table is checked against the native decoder once until the next DDL, not in every transaction;
- in the engine, a staged row with the same key as the row staged just before it is folded into it.

These have no settings.

Three earlier settings are now ON by default (previously OFF): `duckdb_cdc_apply_pipeline`, `duckdb_cdc_apply_accumulate` and `duckdb_cdc_native_decode`. A config that does not set them works like this after the upgrade:

- the next batch is prepared during the COMMIT of the previous one (pipeline);
- accumulated batches commit together. The applier checks `duckdb_cdc_accumulate_bytes` (512 MiB) after each batch, so the last batch can take the total above the threshold;
- the plugin decodes row events itself.

Tables that take part in a FOREIGN KEY, as child or as parent, are not accepted by the staged apply (`duckdb-cdc-apply-pipeline=ON` or `duckdb-cdc-inject-workers` above 1), with native decode on or off: the data transfer stops with ERROR before any row of the batch is written, and the server log names the table. To transfer such tables set `duckdb-cdc-apply-pipeline=OFF` and `duckdb-cdc-inject-workers=1` and restart the server.

To restore the old behavior, set `duckdb-cdc-apply-pipeline=OFF`, `duckdb-cdc-apply-accumulate=OFF` and `duckdb-cdc-native-decode=OFF` in the config and restart the server. Pipeline and accumulate can be changed only this way. `duckdb_cdc_native_decode` can also be turned off at runtime with `SET GLOBAL`.

`duckdb_cdc_batch_bytes` is at most 256 MiB and at most a quarter of `duckdb_cdc_spool_bytes`. A larger value is reduced to a quarter and a warning is written to the error log.

Measurement on AWS Graviton (backlog drain, three runs each): these changes together gave 268 thousand records/s against 163 thousand without them; see `docs/dt-apply-speed-changes.md`, "Apply thread".

Counters. The plugin of this version works only with an engine of plugin API 10 (package `2.0.1-3`). The engine gives the plugin a stage report, and the plugin publishes it together with its own counters in `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'`. The meaning and limits of each counter are in the implementation plan, sections ["flushes and injection"](dt-daemon-plugin-implementation-plan.md#show-status-counters-flushes-and-injection) and ["stage time, volume and consistency"](dt-daemon-plugin-implementation-plan.md#show-status-counters-stage-time-volume-and-consistency).

Limitations. If the read-ahead ends with an error (for example, a damaged spool record), the plugin goes to ERROR, as with a normal read. Only if the second thread could not be started is the batch read in the main thread. Integration tests use the old path by default (pipeline, accumulate and native decode off). So the new defaults are covered by automatic tests less than the old ones.

### 6.2. Waits and reconnects

The applier session waits for another session's lock for at most 2 s (`lock_wait_timeout=2`). Previously error 1205 (lock not acquired) or 1213 (deadlock) in this session stopped the data transfer in ERROR until a manual OFF/ON. Now the applier rolls back the transaction, shows `apply_stage=LOCK_WAIT` and retries until the lock is released. After 10 minutes of waiting, also for an ordinary lock, the state is ERROR while it keeps retrying. Nothing needs to be enabled.

```
 state RUNNING, apply_stage IDLE / APPLYING
        |
        | 1205: lock not acquired within 2 s
        | 1213: deadlock, immediately
        v
 state RUNNING, apply_stage LOCK_WAIT
   rollback; pause 0.25 -> 0.5 -> 1 -> 2 -> 4 s, then every 4 s;
   batches after the last position are read again from the spool
        |                        |
        | commit succeeded       | OFF or shutdown
        v                        v
 state RUNNING,                  state STOPPED; batches
 apply_stage IDLE / APPLYING;    are applied on the next
 log says `the lock wait ended`  enable

 On enable: state RECOVERING, apply_stage LOCK_WAIT
 until the applier opens its tables; then the same.

 Still ERROR: any other SQL error, except those
 that pass, listed below.
```

The applier waits and tries again in the same way when:

- DuckDB runs out of memory or of temporary space, for example because of heavy reports on the target. Raise `duckdb_memory_limit` or limit the reports if this repeats. If DuckDB stopped after an error (`invalidated`), the stream stops, the error says so, and after a restart of the server it continues without losses;
- another session on the target changes the same rows (a write conflict in DuckDB). After a shortage of memory DuckDB can report the same conflict for some rows until the server is restarted: if the wait does not end and nobody else writes to the table, restart the server, and the stream continues without losses;
- another session creates or drops an index on a transferred table at the moment of a commit.

`Duckdb_cdc_error` shows the reason while the applier waits, and after 10 minutes the state becomes ERROR, as for locks.

Where locks on the target come from: a backup holds `FLUSH TABLES WITH READ LOCK` or `BACKUP STAGE`; an administrator ran `LOCK TABLES`; an `ALTER`, `RENAME`, `TRUNCATE` or `DROP` that came from the source waits for an open transaction that read this table.

What you see during the wait:

- `Duckdb_cdc_state` stays RUNNING, and `Duckdb_cdc_error` shows the reason; if the reader has a reason of its own at the same time (no connection to the source, or it stopped with an error), that one is shown first and the reason of the wait follows it; each goes away only when its own side works again. After 10 minutes the state becomes ERROR, while `Duckdb_cdc_apply_stage` stays `LOCK_WAIT`: the applier keeps trying and returns to RUNNING by itself when it can go on;
- `Duckdb_cdc_apply_lock_waits`, `_lock_retries` and `_lock_wait_us` grow. An attempt interrupted by a lock can also increase `Duckdb_cdc_flush_failures`, `Duckdb_cdc_commit_failures` and `Duckdb_cdc_apply_calls`;
- the reader keeps receiving the binary log: received grows, applied stays. If the spool fills up, the state goes to BACKPRESSURE until space is freed;
- each attempt prepares the stage of the same batches again, so a long wait wastes CPU;
- row counters (`Duckdb_cdc_row_changes` and others) are not increased by attempts: they count only applied rows;
- the server log gets a warning at the start of the wait, then once every 60 s, and the message `the lock wait ended` (`the wait ended` for other waits) when the applier moves again.

`SET GLOBAL duckdb_cdc_enabled=OFF` and shutdown do not wait for the lock to be released. The pause is interrupted at once. They do wait for the attempt that is running and for a commit already handed to DuckDB: a wait for a lock in it ends after 2 s, other work, such as writing a large batch, finishes first.

The DDL journal is the table `_duckdb_cdc.ddl_recovery`: the applier marks started and completed DDL in it. Its recovery runs after the spool directory has been checked (stream identity) and locked, so a start with a wrong identity or a directory held by another instance does not touch the journal or the `ddl-done` file. Journal recovery at startup waits for a lock in the same way. If a lock arrives right after transferred DDL, when the applier marks it as completed, only this mark is repeated. Previously such a case ended with ERROR "ambiguous DDL recovery".

Right after DDL the applier saves a small `ddl-done` file in the spool directory. If during this wait the data transfer is turned off, the server is stopped or the process crashes, the next start uses this file to finish the mark; the file is written, read and removed only in the directory that the spool opened, checked and locked at start (owned by the server user, not writable by others, not a symbolic link), even if another directory takes its path later. The file itself must be a regular file of the server user with mode 0600. A marked CREATE, ALTER, DROP or RENAME is not run a second time. Without the mark, TRUNCATE, `CREATE OR REPLACE` and a DROP of several tables run again, which is safe: no rows have been applied after them yet; a RENAME of several tables is recognized by a service table renamed in the same statement. A CREATE or ALTER without the mark is recognized by the definition of the table; ERROR "ambiguous DDL recovery" remains when the definition is not the one the statement gives, or cannot show whether it ran, as after a swap of column names.

The reader connects again by itself, with a pause that grows from 0.1 to 5 s, when the connection breaks, the source has no free connections (1040, 1203, 1226) or the source blocks the host of the target after many failed connections (1129; `Duckdb_cdc_error` then says to run `FLUSH HOSTS` there). This also covers a break during the TLS handshake (2026). A certificate that is not trusted gives the same number; it stops the stream at a start, and the error names the certificate. Errors 2012 and 2005 (a host name that does not resolve) stop the stream too until the first successful connection, because they usually mean a wrong setting. The state is `CONNECTING` meanwhile, and `Duckdb_cdc_error` shows the reason. After 10 minutes in which connections keep failing and nothing new arrives the state becomes ERROR; the reader keeps trying, the state returns to RUNNING by itself, and `SET GLOBAL duckdb_cdc_enabled=OFF` stops it.

The transfer does not depend on the server-wide values of `max_statement_time`, `sql_safe_updates`, `completion_type`, `max_join_size`, `sql_select_limit` and `query_cache_type` of the target.

Keep the query cache of the target off (`query_cache_type=OFF`, the default). With engine 2.0.1-3 a cached `SELECT` over a transferred table keeps its old answer after the data transfer changed the rows, without any error.

A full disk stops the stream. Free the space, then switch the data transfer OFF and ON. If the disk of DuckDB itself was full, a restart of the server can be needed too. For a full disk of `duckdb_cdc_spool_directory`, `Duckdb_cdc_error` keeps saying that there is no space left.

With native decode (the default) rows are written to the DuckDB table bypassing MariaDB table locks, so `LOCK TABLES` on a transferred table usually does not interfere. It is waited for by events that go through `BINLOG` SQL and by the first access to the table after start or DDL. Applying is always stopped by FTWRL, by `BACKUP STAGE` starting from `FLUSH`, and by locks on the `_duckdb_cdc` tables: the DuckDB engine does not declare online backup support, so any write to its tables waits for the backup already at the `FLUSH` stage.

Reads do not stop applying: SELECT, including long aggregates, joins and an open `START TRANSACTION WITH CONSISTENT SNAPSHOT`, see their own snapshot while the applier keeps writing. The exception is DDL from the source: it waits until the open transaction that read the table ends. During each attempt the applier queues for up to 2 s for the table's exclusive metadata lock, and new queries on it wait behind it. If the wait drags on, end such a transaction.

## 7. Stopping and starting again

```sql
SET GLOBAL duckdb_cdc_enabled=OFF;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state';
```

Wait for STOPPED: setting OFF does not mean the current batch ends instantly. Do not forcibly cancel the worker for a normal stop.

To resume with an unchanged configuration:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;
```

After a restart, work continues from the durable checkpoint/spool. Do not change the original bootstrap file/position to the current source head, do not delete the spool and do not clear the checkpoint. With OFF in the config, DT must be enabled again after a restart; set up automatic ON at startup only after a successful bootstrap check.

If the state is ERROR, first study the error and the server log. `apply_stage=LOCK_WAIT` is not a stop, also with state ERROR after 10 minutes of waiting: the applier continues by itself after the lock is released (section 6.2). OFF/ON retries, but does not fix a lost binary log, a schema mismatch or an ambiguous DDL intent. Do not clear the journal to get around an error.

Replacing/removing modules is supported only through maintenance with a MariaDB restart, not hot UNINSTALL. To move from the old bundled DT, stop writes on the source or fix a transaction barrier, wait for a full drain up to it, zero buffered/pending and an empty DDL journal. Save the config and the checkpoint/source coordinates, stop the server, install the matching pair and replace the old named load `DUCKDB_CDC=ha_duckdb.so` with `DUCKDB_CDC=duckdb_cdc.so`. Check old persistent registrations in `mysql.plugin` with the standard maintenance procedure, without editing table files by hand. After the restart check that work continues without resetting the spool/checkpoint and without changing the bootstrap file/position. The packages do not rewrite credentials/config; moving with a backlog/journal is not part of this procedure.

## 8. Tables, columns and character sets

The first change of each table after a start, and after DDL, is checked against the definition on the source. The account needs to see that definition (`REFERENCES` or `SELECT`) over a second connection to the source. While the source is unreachable, changes of a table that was not checked yet wait for it. Without the privilege, or when the second connection is refused, only the number of columns is checked and text is not converted, with a warning. With foreign keys followed, which is the default, the stream still does not start without `REFERENCES`, also when no table has a foreign key (section 4.1); only `duckdb_cdc_cascades=OFF` leaves it at the warning.

| On the source | What happens |
|---|---|
| Text in a character set other than UTF-8, for example `latin1`, `cp1251` or `utf16` | Converted into the `utf8mb4` column of the target. |
| Generated columns | Declare them as ordinary columns on the target; the values arrive from the source. |
| Sequences | Their rows are left out, if the target has no table of that name. |
| A table without a primary key on the target | Stops: the engine needs a key. |
| A table without any unique key on the source, with a primary key on the target | Applied. Rows that repeat a value of the target key replace each other. |
| A table `WITH SYSTEM VERSIONING` | Stops with the name of the table. |
| `COMPRESSED` columns | Stop, as before, now with the name of the table. |

The stream also stops when a change would put values into wrong columns or lose them: the source has more columns than the target, the same columns are in another order, or the target has a primary key that is not unique on the source. Columns that the target lacks at the end of a table stop it too. A text key that is converted cannot take part in a foreign key cascade.

Text made of ASCII characters needs no character set and always passes, except in `utf16`, `ucs2` and `utf32`, and for the punctuation that is a letter in `swe7`. For other text the character set must be the one of the time the row was written. With `binlog_row_metadata=MINIMAL` or `FULL` on the source every row carries it. Without it the definition of today is used, and the stream stops if the definition is read after the table was altered, optimized or indexed later than the waiting rows, for example after a restart, or if the table's columns were altered while those rows waited behind the statement: apply all changes first, or set `binlog_row_metadata=MINIMAL` before you need it. A byte that is no character in its character set stops the stream too.

Limits:

- rows written in the same second as a change of the character set are converted with the new one;
- rows written in the same second as a `CREATE` or `ALTER` of their table are checked for column order and key only when both sides have columns of the same names; an `ALTER` of that second which only reorders columns or changes keys may stop the stream although the rows are right, if the plugin has not created this table or checked its columns since it last started or retried after a lock conflict;
- rows of a `utf16`, `ucs2` or `utf32` table that wait while it is renamed are not converted: without an error they may arrive as other text;
- `utf16`, `ucs2` or `utf32` rows that wait before an `ALTER` of their table to `utf8mb4`, for example `CONVERT TO CHARACTER SET`, may arrive as other text without an error, with any `binlog_row_metadata`. Let the target catch up before such an `ALTER`, or take a new snapshot after it;
- `CREATE TABLE ... SELECT` on the source delays the first change of a table that was not read yet by up to 30 seconds;
- after deleting the checkpoints by hand, delete `_duckdb_cdc`.`source_log` as well, or the stream may stop and say that the source has started its log anew.

The stream also stops if the source has started a log file anew under the same name, because changes may be missing.

## 9. MVP limitations

Apply speed, measured bottlenecks and speedup ideas: `docs/dt-apply-speed-changes.md`, section Bottlenecks and leads.

- One source and one ordered applier. The legacy mode is limited to one database and blocks events outside it; the allowlist supports DML and whitelisted DDL of selected tables in several databases. Unrecognized DDL is not skipped based only on the name of an excluded table.
- ROW/FULL/CRC32; MINIMAL, NOBLOB and FULL_NODUP are not supported modes of this MVP.
- A source transaction above 64 MiB is kept in a file of its own in `duckdb_cdc_spool_directory` until it is applied. Such files count towards `duckdb_cdc_spool_bytes`, but one transaction may be larger than this limit, so there must be room for it on the disk. It is applied in one transaction of the target, slower than ordinary changes. One row event of the source may take up to 1 GiB. XA transactions are not supported.
- Compressed/encrypted event formats are not supported. Do not relax source security requirements for compatibility without separate agreement.
- A limited DDL whitelist; unsupported or ambiguous DDL stops the stream and keeps the backlog.
- No automatic bootstrap/resnapshot, failover or XA.
- Delivery in packages and passing smoke tests do not mean production readiness or passing the full performance gate.

Detailed status and limitations: [implementation plan](dt-daemon-plugin-implementation-plan.md).
