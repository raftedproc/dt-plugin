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

The name of a binary log file must have at least 12 characters, as `source-bin.000001` does. With a shorter one, such as `abcd.000001`, the data transfer does not start.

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
GRANT REFERENCES ON `shop`.* TO 'duckdb_cdc'@'192.0.2.20';
```

The current reader allows exactly `mysql_native_password`. These are privileges for reading the binary log, not for a separate snapshot export. Do not store the real password in shared scripts, shell history or the repository.

Binary log retention must cover the bootstrap time and any possible DT downtime or lag. The async reader does not tell the source that the binary log can already be deleted. Do not purge needed files or run RESET MASTER while a stream is active: after RESET MASTER the stream stops, and a new snapshot is needed.

## 3. Prepare the initial snapshot — required before enabling

There is no built-in initial load inside the daemon. The external `cdc/bootstrap.py` runs a consistent mydumper dump and a data-only myloader restore; instructions and limitations for sysbench are in the [initial snapshot runbook](dt-sysbench-bootstrap.md). It does not restart the server, does not enable the data transfer and does not reset an old stream. The manual workflow without Python for any supported database/set of tables is in the [mydumper snapshot runbook](dt-mydumper-snapshot.md). The bootstrap procedure must provide:

1. A consistent initial schema and rows on the target.
2. User tables on the target with `ENGINE=DuckDB`. Tables without a PRIMARY KEY need `duckdb_require_primary_key=OFF` on the target, see "General rules and limitations".
3. The source file/position that match exactly this snapshot.

You cannot take the current `SHOW MASTER STATUS` after an arbitrary data copy and treat it as the starting position: changes between the copy and that position can be lost or applied twice.

Table names and column definitions must match the source. Do not blindly replace ENGINE as text in arbitrary source DDL.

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
max_allowed_packet=128M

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

Set `max_allowed_packet` on the target to `128M` to start. DT splits large statements between row events. Events sent as SQL grow by about a third, and an UPDATE can include both the old and new row.

Each schema metadata statement must also fit in one packet. If DT reports that it is too large, stop DT, raise the target's global `max_allowed_packet` above the reported byte count and save the setting in the server configuration. Start DT again without resetting the saved position.

Keep the query cache of the target off (`query_cache_type=OFF`, the default). With engine 2.0.1-3 a cached `SELECT` over a transferred table keeps its old answer after the data transfer changed the rows, without any error.

`duckdb-ignore-pk=ON` makes the engine create target tables without a primary key index in DuckDB; the tables still declare their PRIMARY KEY in MariaDB, and DT finds the rows by it. Set it before the target tables are created: it does not change existing tables. With the engine default (OFF) uniqueness is checked again on the target. A text key that is not UTF-8 on the source gets a similar `utf8mb4` collation there, which can count two different keys as one: `'ёж'` and `'еж'` of `cp1251_general_ci`, or `'ü'` and `'u'` of `latin1_general_ci`. The data transfer then stops with ERROR on rows that the source accepts, and the error says so. The index also slows down applying. Both compaction modes skip tables with separate indexes, including the unique expression index on collated primary keys.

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

**This table describes DML.** The rules for DDL and renames are below.

#### General rules and limitations

Do not set `duckdb-cdc-database` and `duckdb-cdc-include-tables` together. If include_tables is absent, the old single-database mode is kept; an explicit empty or whitespace-only value is an error, not a way to turn off the filter.

- `app.orders` selects one table, `crm.*` selects all tables of a database. New tables under `crm.*` are selected too, but their creation must go through the supported DDL path. There is no regex, exclude, column/row filtering or separate source → target name mapping. `*.*`, `app.order_*` and `app.%` are not supported.
- Rule components are unquoted names of letters (also outside ASCII), digits, `_`, `$` and `-`, 1..64 characters in UTF-8. Spaces are allowed around CSV items, not inside names; `%` and partial `*` are forbidden, `_` is an ordinary character. A table whose name has other characters can be selected with `db.*`.
- Before enabling, load a consistent snapshot of all selected tables with the original names, column order/types and PK. The selected tables of snapshot P0 must be created on the target in advance as DuckDB tables; new ones after P0 are created by the stream. Excluded tables may be missing.
- With a list of tables the source and the target must have the same actual `lower_case_table_names`, because the list could miss tables otherwise. With one configured database (`duckdb-cdc-database`) they may differ: if the target does not distinguish letter case and the source does, the log gets a warning, and the stream stops when two names of the source would become one: two tables that differ in letter case alone, or a DDL that writes a name in another case than an existing table has. A rename that changes only the letter case stops it too. With a list the reader checks the setting before the first filtered apply and before replaying the pending DDL journal, so the source must be reachable at start/restart even when a local backlog exists. Until journal recovery finishes, metrics_ready=0 and apply_stage=RECOVERING. Letters outside ASCII are folded as the server does it.
- In a mixed transaction the selected changes are committed together with the checkpoint; a fully excluded transaction advances the checkpoint with no user writes. The applied/lag counters describe the processed source cursor, including skipped changes, not the number of written rows.
- **DDL of selected tables is run on the target**, one statement at a time, between transactions: CREATE TABLE with all ordinary types, also LIKE, SELECT and OR REPLACE; ALTER TABLE with any mix of ADD, DROP, MODIFY, CHANGE, RENAME COLUMN, defaults, comments, keys, character sets, partitions and RENAME TO; TRUNCATE; DROP and RENAME of one or several tables; CREATE and DROP DATABASE. An explicit `db.table` takes precedence over the default database of the event. The plugin rewrites the statement for DuckDB tables: unique, full-text and foreign keys, CHECK and partitions are left out, because the source has already checked the rows. It runs with the `sql_mode`, the time and the time zone of the source, and with `ALGORITHM=COPY` when the type of a column changes, so old rows get the same values.
- **DDL of tables outside the list never stops the stream**; only the position moves on. The exceptions are a rename into or out of the list, an exchange of a partition with a selected table, and a change of the referenced columns of a table from which rows of selected tables cascade.
- What stops the stream, with the reason in the error, because the log does not have the rows or the engine does not have the type:
  - `ALTER IGNORE`, and a new column that is numbered by AUTO_INCREMENT or filled by `UUID()`, `NEXTVAL()` and the like, on a table with rows;
  - in one ALTER without a strict `sql_mode`, a new column and a column with NULLs that becomes `NOT NULL`;
  - `EXCHANGE`, `CONVERT` of partitions, `DISCARD` and `IMPORT TABLESPACE`, `DROP` and `TRUNCATE PARTITION` with rows for `PARTITION BY KEY`, for text columns in `RANGE COLUMNS`, and for text that is not UTF-8 in `LIST COLUMNS`;
  - a change between `BLOB` and text that is not UTF-8, when it has letters outside ASCII;
  - types `GEOMETRY` and `VECTOR`, engines such as CONNECT, and tables without a PRIMARY KEY when the target has `duckdb_require_primary_key=ON`, the default;
  - a conversion between TIMESTAMP and other types in the `SYSTEM` time zone of the source, when the target runs in another zone;
  - DDL of a session with a named time zone, such as `Europe/Berlin`, until the time zone tables are loaded on the target (`mariadb-tzinfo-to-sql`). Then switch the data transfer OFF and ON.
- `DROP DATABASE` drops the transferred tables of the database on the target, and the database itself only when nothing else is left in it.
- `DROP PARTITION` and `TRUNCATE PARTITION` delete the rows that were in the partition. The plugin knows the partitions from the source at the first start and follows them afterwards.
- **DDL that changes no rows is skipped.** It is not run on the target, the stream goes on, and the error log of the target names each statement and its place in the source log. `Duckdb_cdc_skipped_ddl` counts them since the server start.

  | Statement on the source | What it means for the target |
  |---|---|
  | GRANT, REVOKE, SET PASSWORD, SET DEFAULT ROLE, and CREATE, ALTER, DROP, RENAME of USER and ROLE | Accounts of the target are managed separately. The log shows only the kind of statement, without names or passwords. |
  | ANALYZE, OPTIMIZE, FLUSH | Nothing to do. |
  | CREATE, ALTER, DROP of VIEW, PROCEDURE, FUNCTION, PACKAGE | A warning in the log. If queries on the target use such an object, change it there too, otherwise they keep the old definition. `RENAME TABLE` of a view still stops the stream. |
  | CREATE, ALTER, DROP of TRIGGER and EVENT | Rows that they change on the source, also in other tables, arrive as rows. Do not create them on the target: the changes would be made twice. |
  | CREATE, ALTER, DROP of SEQUENCE | Nothing to do. The values arrive in the rows of the tables, and the rows of the sequence itself are skipped. If `CREATE OR REPLACE` puts a sequence in the place of a table, the stream stops, because the target still has the table. |
  | CREATE INDEX, DROP INDEX, and an ALTER TABLE with nothing but indexes, COMMENT, AUTO_INCREMENT, ENGINE=InnoDB, ROW_FORMAT, ALGORITHM and LOCK | Unique indexes too: the source has already checked the rows. If the source drops, renames or replaces a unique index that the target has, it is dropped on the target too. |

  Convert a table of the engines CONNECT, FEDERATED or MERGE to InnoDB only before the snapshot: its rows are not in the source log.

  REPAIR stops the stream, because it can remove rows.
- Names of databases, tables, columns and keys may have any characters except control characters. With engine 2.0.1-3 a table name outside ASCII stops the stream; the next engine version fixes this.
- Comments in DDL are allowed. The content of `/*!50100 ... */` and `/*M!100100 ... */` is run as the source runs it. An ALTER that the source logs in two phases runs on the target when the source has finished it. A MEMORY table is emptied on the target after a restart of the source, as the source logs it.
- These source events stop the stream with ERROR:
  - an event that says that the source lost changes, for example when a statement on a non-transactional table is larger than the statement cache of the log. Take a new snapshot;
  - a crash of the source in the middle of writing a transaction to its log. The file then ends with half an event, and the source answers with error 1236. Take a new snapshot.
- CREATE TABLE without a collation gets the one that the source used, not the default of the target: the default of the source database, or for `CHARSET=utf8mb4` the source's default utf8mb4 collation. The plugin asks the source for this, so the source must be reachable when such a statement is applied, and its account must see the database (`REFERENCES` is enough).
- **The target stores only UTF-8 text.** Tables of the source may have any character set, such as latin1 or cp1251. The plugin creates their text columns as `utf8mb4` with a similar collation and converts every row. A `TEXT` becomes a `MEDIUMTEXT`, and so on, because the same text can need more bytes. If the columns together could need more than a row may have, `VARCHAR` columns longer than 63 letters become `MEDIUMTEXT` too. A key of more than 768 letters does not fit and stops the stream. `ENUM` and `SET` with letters outside ASCII get the collation `utf8mb4_bin`, so that members which differ only in an accent stay different; a query on the target must then write them exactly. If a member has a letter that its character set lacks, such as `ENUM('a','ё')` in latin1, the source keeps `?` and the target the letter. When you create such a table on the target yourself, use `utf8mb4` too. When the source changes a table to a smaller character set and loses letters, the target loses the same ones; for `ENUM` and `SET` the stream stops. For other character sets the account needs `REFERENCES`, also with `duckdb_cdc_cascades=OFF`: without it the plugin does not see them.
- **Tables without a PRIMARY KEY** are transferred when the target has `duckdb_require_primary_key=OFF`. A change of such a table finds its row by the values of all columns, so equal rows are counted right, but every changed or deleted row is searched on its own in the whole table, so large changes are slow, and slower for each row as the table grows. On a busy machine an UPDATE of every row took 8 s for 1,000 rows, 43 s for 3,000 and 216 s for 10,000. All later changes wait for it. Transactions with such tables are applied one after another, not in parallel. If you can, add a key on the source. A column named `rowid` in such a table stops the stream at the first UPDATE or DELETE. Do not add a key only on the target: rows that differ on the source would replace each other, so the first start refuses it, unless the source has a `UNIQUE` key over `NOT NULL` columns within that key.
- **Leave `binlog_row_image=FULL` in every session of the source** and `log_bin_compress=OFF`. A row without all its columns and a compressed log stop the stream.
- **STORED generated columns** are computed again on the target. Some depend on the session that wrote the row, whose settings the log does not say: on its time zone, if they are computed from a TIMESTAMP (a test for NULL is allowed) or through `UNIX_TIMESTAMP()` or `FROM_UNIXTIME()`, and on its `sql_mode`, if a text is cast to a date. The stream stops when the global time zones of the two servers differ, or when the global `sql_mode` of the source has `NO_ZERO_DATE`, `NO_ZERO_IN_DATE` or `ALLOW_INVALID_DATES` and such a column depends on it. Otherwise it goes on, and the log warns once for each table after a start: rows of a session that sets another value only for itself can get another value on the target. If that matters, make the column VIRTUAL or an ordinary one on the source. The log also warns when a generated column has a division and the two servers have another global `div_precision_increment`. A generated column, also a VIRTUAL one, that uses the bytes of a text column that is not UTF-8, as `MD5(url)`, `LENGTH(url)` or `HEX(url)` do, stops the stream too, because the target stores the text as UTF-8.
- A byte above 127 in an `ascii` column, which InnoDB accepts, stops the stream. Clean such values on the source or convert the column.
- `CHARSET=utf8` means `utf8mb4` on a source with an `old_mode` without `UTF8_IS_UTF8MB3`. The plugin asks the source for the global value and for the table; a session that changes `old_mode` for itself can be missed if the table is gone or changed when its statement is applied.
- **Do not change character sets between the snapshot and the first start.** The log does not say in which character set a text was written. If the source gave text another character set than UTF-8 in that time, or changed text of a table that has such columns or such a default, the stream stops: take a new snapshot. A change from UTF-8 to UTF-8, such as another collation or a longer type, does not matter. If a table was converted from another character set to UTF-8, the stream stops at the first earlier text that is not valid UTF-8.
- The table on the target must have the same columns in the same order as on the source. The order is checked at the first start of a stream, when it has reached the moment at which the columns were read, for tables with the same set of names on both sides. Until then values can stand in the wrong columns, so do not read the target before it has caught up the first time. The number of columns is checked at the first change of a table after a start or a DDL. A difference stops the stream with ERROR. A hidden column of a `UNIQUE` key over long columns makes the plugin ask the source about the table; the source must then be reachable. If the source has already dropped or renamed such a table, its older changes stop the stream: take a new snapshot.
- Of a table WITH SYSTEM VERSIONING only the present rows are transferred, without their history. Period columns that the source hides do not exist on the target. A table with versions whose rows also cascade to other tables stops the stream, and so does one that numbers its versions by transactions (`BIGINT UNSIGNED ... AS ROW START`).
- `COMPRESSED` columns are ordinary columns on the target.
- SAVEPOINT and ROLLBACK TO SAVEPOINT inside a transaction are supported: rows that the source rolled back are not applied. If one transaction uses the same savepoint name at two places and the source logs a ROLLBACK TO it, the log does not say which one is meant (one of them can come from a stored function), and the stream stops with ERROR. It also stops when a stored function rolls back to its own savepoint and then changes rows again, and when the source received the transaction from another server: a table can be non-transactional there, and its rows stay. The source logs such a rollback only when the transaction also changed a non-transactional or temporary table. One case is not noticed: a source that was a copy of another server and later got its own old transactions back, with rows of a non-transactional table in them.
- RENAME across the filter boundary is forbidden in both directions: an incoming rename does not replace a snapshot of the existing rows. Two selected names are allowed only within one database; the engine does not support cross-schema rename. Two excluded names may be in different databases.
- One RENAME TABLE may rename several tables, also in a chain where a table takes the name another one just gave up (`t TO t_old, t_new TO t, t_old TO t_new`). The target runs it as one statement too, so readers see either the old set of tables or the new one. The filter is checked for each table by its first and last name in the statement: a swap of two selected tables through an excluded temporary name is applied, excluded tables in the same statement are skipped. The temporary name must be free on the target.
- After a swap of tables with AUTO_INCREMENT engine 2.0.1-3 refuses to DROP them on the target, and a DROP from the source then stops the stream with ERROR. This also happens after separate single RENAMEs. TRUNCATE, ALTER ADD COLUMN and row changes work.
- The pending DDL journal holds the statement of the source with its settings and is checked again against the same filter during recovery. A CREATE/ALTER that ran but has no durable completion marker is recognised by its result; if the table looks different from what the statement makes, the stream stays in ERROR. Manual reconciliation of the catalogs is not replaced by automatic replay. CREATE IF NOT EXISTS does not fix schemas that already diverged; a PK and a consistent bootstrap remain required.
- The list is immutable for a stream. Reordering, duplicates and exact rules under an already given `db.*` are allowed, but a change in the actual selected set blocks resume with an identity mismatch. Do not work around it by deleting metadata/spool or by a new stream without a consistent bootstrap.
- The new scope is bound by SHA256 to the checkpoint/spool; the legacy column `source_database` is empty in a filtered checkpoint. There is no automatic migration of an old single-database stream.
- Filtering happens after durable capture: the raw spool also contains excluded data. It does not reduce upstream traffic and is not a security boundary.

Keep the DT runtime OFF until the bootstrap and the settings are checked.

### Foreign keys

InnoDB removes and changes child rows by itself for `ON DELETE` and `ON UPDATE` with `CASCADE` or `SET NULL`, and does not log these changes. The plugin repeats them on the target, in the same transaction as the parent row:

- at the first start of a stream it reads the foreign keys from the source, as they are at that moment, and stores them in `_duckdb_cdc.foreign_keys`; DDL from the source keeps the stored copy current, also new and dropped foreign keys;
- a transaction that deletes parent rows or changes their key is applied outside the staged apply, so it is slower than an ordinary one. Deletes from one parent table that follow each other are repeated together, as long as nothing else changes its child tables in between; mixed with other changes, every such delete searches each child table once. A changed key of a parent is always repeated on its own, one statement for each parent row and child table, so avoid changing many keys at once. All other transactions are not affected. If a table is being compacted online at that moment (`duckdb_cdc_vacuum_online`), this compaction is given up and starts again later;
- create the target tables without foreign keys: the target does not need them for this. A foreign key on the target itself stops the stream as soon as DuckDB refuses a row because of it.

The data transfer stops with ERROR and names the table instead of leaving different rows when it cannot repeat a cascade exactly:

- the source account does not see the foreign keys of a transferred table; `SELECT` alone is not enough. The same holds for tables of other databases that the cascade goes through. Add the `REFERENCES` privilege above and enable the data transfer again. A privilege on single tables is not enough for a transferred database. If the error stays and names one table, grant it on that table too;
- a table with such foreign keys was renamed, dropped or got or lost a foreign key on the source after the snapshot and before the foreign keys were read. Child rows may already be missing or left over: take a new snapshot. To avoid this, enable the data transfer soon after the snapshot, and before an upgrade let the target catch up. One case is not noticed: a table that was renamed in that period to a name that a `DENY` hides from the account;
- a change to a parent outside the table filter needs a cascade while older changes are still queued at the first start. Even two definitions with the same column count can put the parent key in different positions. DT stops before applying the change. Include the parent in a new snapshot and table selection, or take a fresh snapshot and start the transfer before writes resume.
- a parent table outside the allowlist was replaced by another table;
- the key is not an integer, not `BINARY`/`VARBINARY` and not `CHAR`/`VARCHAR` with printable ASCII values; `ON UPDATE` does not work for text keys. A text key also needs a UTF-8 character set, `ascii`, `latin1`, `latin2`, `cp1250` to `cp1257`, `greek` or `koi8`, and a `general`, `swedish`, `unicode` or `uca1400` collation without a language, or a `_bin` one, with the same letter-case rule on both sides. NO PAD collations are not supported;
- the cascade goes through a table that is not transferred and on to transferred ones, or the referenced columns of a parent table outside the allowlist have changed or moved;
- a key changed by a cascade is itself referenced with `ON UPDATE CASCADE` or `SET NULL`;
- the source dropped a foreign key by a generated name such as `1`, and the plugin does not know the name of a cascading key that was created without one. Give names to foreign keys that you want to drop later;
- one statement deletes a parent row and also writes matching rows into the child table, for example from a trigger.

`SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_cascades'` tells whether tables with cascading foreign keys can be trusted:

| Value | Meaning |
|---|---|
| `COMPLETE` | Cascades have been repeated since the first change of this stream, or the source has no such keys. After a first start with a backlog this is certain once the target has caught up. |
| `PARTIAL` | A part of the stream was applied without repeating them, by an older version or with `duckdb_cdc_cascades=OFF`. Rows that the source deleted may remain. The plugin does not repair them: take a new snapshot and start a new stream. |
| `OFF` | Cascades are not repeated. |
| `UNKNOWN` | The foreign keys have not been read yet. |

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
| `Duckdb_cdc_apply_stage` | Current applier stage; `LOCK_WAIT` means applying waits for a lock held by another session (section 6.2) |
| `Duckdb_cdc_apply_lock_waiting_since` | Unix time at which the present wait began, 0 when applying does not wait. After 10 minutes of waiting the state is ERROR (section 6.2) |
| `Duckdb_cdc_apply_lock_waits`, `Duckdb_cdc_apply_lock_retries`, `Duckdb_cdc_apply_lock_wait_us` | Number of lock waits, number of failed attempts (including the first) and total wait time since server start |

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
- accumulated batches commit together. The applier checks `duckdb_cdc_accumulate_bytes` (512 MiB) after each batch. It counts the bytes of the row events plus 128 bytes for each row, close to what small rows take in memory. These rows are outside `duckdb_memory_limit`, and up to twice this size can be held at once: the rows being committed and the next ones. The check comes after a batch, so the last batch can take the total above the threshold;
- the plugin decodes row events itself.

Tables that take part in a FOREIGN KEY, as child or as parent, are not accepted by the staged apply (`duckdb-cdc-apply-pipeline=ON` or `duckdb-cdc-inject-workers` above 1), with native decode on or off: the data transfer stops with ERROR before any row of the batch is written, and the server log names the table. To transfer such tables set `duckdb-cdc-apply-pipeline=OFF` and `duckdb-cdc-inject-workers=1` and restart the server.

To restore the old behavior, set `duckdb-cdc-apply-pipeline=OFF`, `duckdb-cdc-apply-accumulate=OFF` and `duckdb-cdc-native-decode=OFF` in the config and restart the server. Pipeline and accumulate can be changed only this way. `duckdb_cdc_native_decode` can also be turned off at runtime with `SET GLOBAL`.

`duckdb_cdc_batch_bytes` is at most 256 MiB and at most a quarter of `duckdb_cdc_spool_bytes`. A larger value is reduced to a quarter and a warning is written to the error log.

Measurement on AWS Graviton (backlog drain, three runs each): these changes together gave 268 thousand records/s against 163 thousand without them; see `docs/dt-apply-speed-changes.md`, "Apply thread".

Counters. The plugin of this version works only with an engine of plugin API 10 (package `2.0.1-3`). The engine gives the plugin a stage report, and the plugin publishes it together with its own counters in `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'`. The meaning and limits of each counter are in the implementation plan, sections ["flushes and injection"](dt-daemon-plugin-implementation-plan.md#show-status-counters-flushes-and-injection) and ["stage time, volume and consistency"](dt-daemon-plugin-implementation-plan.md#show-status-counters-stage-time-volume-and-consistency).

Limitations. If the read-ahead ends with an error (for example, a damaged spool record), the plugin goes to ERROR, as with a normal read. Only if the second thread could not be started is the batch read in the main thread. Integration tests use the old path by default (pipeline, accumulate and native decode off). So the new defaults are covered by automatic tests less than the old ones.

### 6.2. Lock waits

The applier session waits for another session's lock for at most 2 s (`lock_wait_timeout=2`). Previously error 1205 (lock not acquired) or 1213 (deadlock) in this session stopped the data transfer in ERROR until a manual OFF/ON. Now the applier rolls back the transaction, shows `apply_stage=LOCK_WAIT` and retries until the lock is released. Nothing needs to be enabled.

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

- DuckDB runs out of memory or of temporary space, for example because of heavy reports on the target. Raise `duckdb_memory_limit` or limit the reports if this repeats. If DuckDB stopped after an error (`invalidated`), the stream stops, the error says so, and after a restart of the server it continues without losses. Higher limits for the memory and the temporary files of DuckDB make both less likely;
- another session on the target changes the same rows (a write conflict in DuckDB). The rows of the source win when that session has ended its transaction; in a table without a PRIMARY KEY a row that was changed there cannot be found any more, and the stream stops. After a shortage of memory DuckDB can report the same conflict for some rows until the server is restarted: if the wait does not end and nobody else writes to the table, restart the server, and the stream continues without losses;
- another session creates or drops an index on a transferred table at the moment of a commit;
- a DDL needs a question to the source and the source is away. This question takes a second connection, so the source account needs at least two; if it may have only one, the stream stops with ERROR.

`Duckdb_cdc_error` shows the reason while the applier waits, and after 10 minutes the state becomes ERROR, as for locks.

The reader connects again by itself, with a pause that grows from 0.1 to 5 s, when the connection breaks or the source has no free connections (1040, 1203, 1226). This also covers a break during the TLS handshake (2026). A certificate that is not trusted gives the same number; it stops the stream at a start, and the error names the certificate. Errors 2012 and 2005 (a host name that does not resolve) stop the stream too until the first successful connection, because they usually mean a wrong setting. The state is `CONNECTING` meanwhile, and `Duckdb_cdc_error` shows the reason.

The transfer does not depend on the server-wide values of `max_statement_time`, `sql_safe_updates`, `completion_type`, `max_join_size`, `sql_select_limit` and `query_cache_type` of the target.

A full disk stops the stream, and the error names the disk. Free the space, then switch the data transfer OFF and ON. If the disk of DuckDB itself was full, a restart of the server can be needed too.

Where locks on the target come from: a backup holds `FLUSH TABLES WITH READ LOCK` or `BACKUP STAGE`; an administrator ran `LOCK TABLES`; an `ALTER`, `RENAME`, `TRUNCATE` or `DROP` that came from the source waits for an open transaction that read this table.

What you see during the wait:

- `Duckdb_cdc_state` stays RUNNING, and `Duckdb_cdc_error` shows the reason. After 10 minutes the state becomes ERROR, while `Duckdb_cdc_apply_stage` stays `LOCK_WAIT`: the applier keeps trying and returns to RUNNING by itself when it can go on;
- `Duckdb_cdc_apply_lock_waits`, `_lock_retries` and `_lock_wait_us` grow. An attempt interrupted by a lock can also increase `Duckdb_cdc_flush_failures`, `Duckdb_cdc_commit_failures` and `Duckdb_cdc_apply_calls`;
- the reader keeps receiving the binary log: received grows, applied stays. If the spool fills up, the state goes to BACKPRESSURE until space is freed;
- each attempt prepares the stage of the same batches again, so a long wait wastes CPU;
- row counters (`Duckdb_cdc_row_changes` and others) are not increased by attempts: they count only applied rows;
- the server log gets a warning at the start of the wait, then once every 60 s, and the message `the lock wait ended` when the applier moves again.

`SET GLOBAL duckdb_cdc_enabled=OFF` and shutdown do not wait for the lock to be released. The pause is interrupted at once. The current attempt and the wait for an already submitted commit each last at most 2 s. A question about a table definition to a source that does not answer can take up to 30 s. A single step that searches or copies a large table is finished first: an ALTER from the source, one statement of a cascade, or one row event of an UPDATE or DELETE of a table without a PRIMARY KEY, which holds about 8 KB of rows (`binlog_row_event_max_size`).

The DDL journal is the table `_duckdb_cdc.ddl_recovery`: the applier marks started and completed DDL in it. Its recovery runs after the spool directory has been checked (stream identity) and locked, so a start with a wrong identity or a directory held by another instance does not touch the journal or the `ddl-done` file. Journal recovery at startup waits for a lock in the same way. If a lock arrives right after transferred DDL, when the applier marks it as completed, only this mark is repeated. Previously such a case ended with ERROR "ambiguous DDL recovery".

Right after DDL the applier saves a small `ddl-done` file in the spool directory. If during this wait the data transfer is turned off, the server is stopped or the process crashes, the next start uses this file to finish the mark; the file is written, read and removed only in the directory that the spool opened, checked and locked at start (owned by the server user, not writable by others, not a symbolic link), even if another directory takes its path later. The file itself must be a regular file of the server user with mode 0600. A RENAME of several tables uses the table `_duckdb_cdc.rename_pending` instead of the file: a swap of tables with the same structure leaves the catalog looking the same, so the same statement also renames this table to `rename_finished`, and after a crash its name shows whether the swap ran. With engine 2.0.1-3, if the server dies in the short time between moving its own table definitions and the DuckDB commit, the two catalogs name the tables differently. The start is then refused with "DDL catalog mismatch" and nothing is applied; this is possible for a RENAME of one table too. The plugin does not repair it: take a new snapshot. Do not remove these tables while the stream is stopped with an unfinished DDL; without them the start is refused with "ambiguous DDL recovery". CREATE, ALTER, DROP and RENAME are not run a second time; TRUNCATE runs again, and that is safe: no rows have been applied after it yet. If the process crashed between the end of a CREATE or ALTER and writing the file to disk, or if the spool directory was replaced, the plugin makes the same table under the name `_duckdb_cdc.ddl_probe`, compares it with the real one and removes it. If they are equal (and a created table is empty), the statement counts as done. Otherwise the start is refused with ERROR "ambiguous DDL recovery".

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

## 8. MVP limitations

Apply speed, measured bottlenecks and speedup ideas: `docs/dt-apply-speed-changes.md`, section Bottlenecks and leads.

- One source and one ordered applier. The mode with one database stops at changes of rows outside it.
- ROW/FULL/CRC32; MINIMAL, NOBLOB and FULL_NODUP are not supported modes of this MVP.
- A source transaction above 64 MiB is kept in a file of its own in `duckdb_cdc_spool_directory` until it is applied. Such files count towards `duckdb_cdc_spool_bytes`, but one transaction may be larger than this limit, so there must be room for it on the disk. It is applied row by row in one transaction of the target, slower than ordinary changes.
- Compressed/encrypted event formats are not supported. Do not relax source security requirements for compatibility without separate agreement.
- XA transactions wait in a file in `duckdb_cdc_spool_directory` after `XA PREPARE` and are applied at `XA COMMIT`. One that was prepared before the snapshot and committed after it stops the stream. With `binlog_format=MIXED` on the source, a transaction that has both rows and statements in the log stops the stream too.
- No automatic bootstrap/resnapshot or failover.
- Delivery in packages and passing smoke tests do not mean production readiness or passing the full performance gate.

Detailed status and limitations: [implementation plan](dt-daemon-plugin-implementation-plan.md).
