# Create a mydumper snapshot for the DuckDB CDC plugin

This is a **manual workflow without the Python bootstrap helper**. Use mydumper to export a consistent snapshot of a MariaDB database or selected tables, restore that snapshot into MariaDB tables using `ENGINE=DuckDB`, and start the separate CDC plugin from the snapshot's binlog coordinates.

The consistency rule is:

```text
replica = snapshot(P0) + selected source transactions after P0
```

The dump and CDC do not have to start at the same wall-clock time. They must share the **same logical starting point P0**.

Examples below use `app.orders`, `app.customers`, and `crm.contacts`. Replace the example names, accounts, endpoints, and paths. Do not execute all selection alternatives against the same output directory.

## 1. Prerequisites

### Source

- Use the MariaDB server whose **local binlog** CDC will read. Taking a dump from another replica and using its upstream coordinates is outside this procedure.
- Enable binary logging with a valid server ID and `ROW/FULL/CRC32`. Existing writer sessions must also use the required settings.
- Selected objects must be InnoDB base tables with PRIMARY KEYs and schemas compatible with the DuckDB storage engine and CDC. A database name being arbitrary does not mean every MariaDB datatype or DDL feature is supported.
- Freeze DDL affecting the selected objects from preparation through bootstrap validation. Source DML may continue after the snapshot synchronization step.
- Retain binlogs from P0 throughout **dump + transfer + restore + catch-up**, with headroom for delays. CDC does not tell the source when a binlog is safe to purge.
- Do not run RESET MASTER, purge required logs, replace the source, or change its endpoint while bootstrapping.

Check through an authenticated administrative connection:

```sql
SELECT @@global.log_bin, @@global.server_id,
       @@global.binlog_format, @@global.binlog_row_image,
       @@global.binlog_checksum, @@global.lower_case_table_names;
```

Use a dedicated backup account with SELECT access to the selected objects and the metadata/locking privileges required by the MariaDB version and mydumper. These can include RELOAD, PROCESS, and BINLOG MONITOR. Determine the grants with the DBA; this runbook does not claim a tested minimal privilege set.

### Target

- Install/load matching engine and CDC modules; both declare STABLE maturity.
- Leave **`duckdb_cdc_enabled=OFF` and CDC state STOPPED** until restore and initial validation finish.
- Use a new stream and separate empty spool, without an existing checkpoint or unresolved CDC DDL journal state.
- Use the same `lower_case_table_names` as the source.
- Target tables must be absent or empty and must preserve source database/table names, column order, compatible types, and PRIMARY KEYs.
- Do not allow independent writers, target DDL, or another replication applier to modify these tables.

## 2. Choose the dump and CDC selection together

Use `duckdb-cdc-include-tables` for selected tables or multiple databases. Do not also set legacy `duckdb-cdc-database`.

| Snapshot contents | mydumper selection | CDC selection |
|---|---|---|
| All base tables of `app` | `--database=app` | `app.*` |
| Two tables of `app` | `--database=app --tables-list=app.orders,app.customers` | `app.orders,app.customers` |
| All base tables of two databases | `--database=app,crm` | `app.*,crm.*` |
| Selected tables across databases | `--database=app,crm --tables-list=app.orders,app.customers,crm.contacts` | `app.orders,app.customers,crm.contacts` |

Quote shell selector arguments when adapting the examples, especially if an allowed identifier contains `$`; do not let the shell expand part of a name. The CDC selections in this document belong in an option file, not an unquoted shell glob.

**Run one mydumper process for the entire selected set.** Separate per-table or per-database dumps taken under writes generally have different snapshots and P0 values; they cannot be combined into one CDC stream with a single position.

The CDC allowlist is not a regex:

- supported rules are `database.table` and `database.*`;
- components use unquoted ASCII `[A-Za-z0-9_$]`, 1–64 bytes;
- spaces inside names, `*.*`, partial wildcards, excludes, row filters, and name remapping are not supported;
- system databases, including `_duckdb_cdc`, are reserved;
- `app.*` includes future tables, whose creation must follow supported CDC DDL rules.

Do not dump only two tables and then configure `app.*` if other existing tables of `app` have no snapshot on the target. Conversely, omit unselected objects from the restore rather than expecting CDC to keep them current.

Do not use mydumper `--where`, `--updated-since`, or partition-only selection for this bootstrap: CDC has no corresponding row/partition predicate. An explicit inventory of selected tables should be retained with the dump.

In a source transaction touching selected and excluded tables, CDC applies the selected changes together with its checkpoint. Filtering happens **after capture**: raw spool files can contain excluded data, so they are not a security boundary. Unsupported or ambiguous DDL may stop the stream even outside the allowlist; see [CDC replica setup](cdc-replica-setup.md).

## 3. Obtain the pinned tools

The commands were checked with **mydumper/myloader v1.0.19-1** from the official [GitHub release](https://github.com/mydumper/mydumper/releases/tag/v1.0.19-1), not the old distribution package.

This package example is specifically for **Ubuntu 24.04 noble / amd64**. Its runtime dependencies must be present. For another platform, select the correct release asset and verify its checksum and options separately; do not reuse this asset or checksum blindly.

Arrange a private, operator-owned `/srv/cdc` directory with mode 0700. Extract the tools without installing them system-wide:

```bash
umask 077
mkdir -m 700 /srv/cdc/tools

gh release download v1.0.19-1 --repo mydumper/mydumper \
  --pattern mydumper_1.0.19-1.noble_amd64.deb --dir /srv/cdc/tools

printf '%s  %s\n' \
  067ac512ae2db2a888e8cc9755adfb817976d041f0daee3d480e1f7002dd4fba \
  /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb | sha256sum -c -
```

Continue only after successful checksum verification:

```bash
dpkg-deb -x /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb /srv/cdc/tools/root
MYDUMPER=/srv/cdc/tools/root/usr/bin/mydumper
MYLOADER=/srv/cdc/tools/root/usr/bin/myloader
"$MYDUMPER" --version
"$MYLOADER" --version
```

Keep both binaries from the same release. This manual workflow does not perform the helper's automatic binary/package verification.

## 4. Configure the backup connection

Create `/srv/cdc/source-mydumper.cnf` with mode 0600 using a protected editor. Do not pass the password in argv or shell history:

```ini
[client]
host=oltp-primary.example.net
port=3306
protocol=tcp
user=snapshot_backup
password="REPLACE_IN_PRIVATE_FILE"

[mydumper]
ssl-mode=VERIFY_IDENTITY
ca=/srv/cdc/source-ca.pem
```

The hostname must match the source certificate. For mutual TLS, add `cert` and `key` to `[mydumper]`. Values in the tool-specific section use mydumper's key-file syntax: do not enclose numeric options or `VERIFY_IDENTITY` in literal quotes. The password in `[client]` uses the normal MySQL client option-file quoting rules.

Explicit `protocol=tcp` prevents `localhost` from silently selecting a local default socket. Do not disable certificate verification to get a connection working.

Use your normal separately secured MariaDB administrative connection for the SQL checks in this document: TLS options in `[mydumper]` do not configure the standalone `mariadb` client.

## 5. Run exactly one consistent dump

In Bash, define common options:

```bash
DUMP=/srv/cdc/export-p0

test ! -e "$DUMP"
COMMON=(
  --defaults-file=/srv/cdc/source-mydumper.cnf
  --outputdir="$DUMP"
  --logfile=/srv/cdc/export-p0-mydumper.log
  --threads=4
  --rows=100000
  --sync-thread-lock-mode=FTWRL
  --trx-tables
  --source-data=0
  --format=INSERT
  --complete-insert
  --hex-blob
  --tz-utc
  --set-names=utf8mb4
  --no-views
  --verbose=2
)
```

Do not continue if the output path already exists. Choose **one** alternative below, using the selection from step 2.

### A. A complete database

```bash
"$MYDUMPER" "${COMMON[@]}" --database=app
```

CDC selection: `duckdb-cdc-include-tables=app.*`.

### B. Specific tables of a database

```bash
"$MYDUMPER" "${COMMON[@]}" \
  --database=app --tables-list=app.orders,app.customers
```

CDC selection: `duckdb-cdc-include-tables=app.orders,app.customers`.

### C. Complete databases in one snapshot

```bash
"$MYDUMPER" "${COMMON[@]}" --database=app,crm
```

CDC selection: `duckdb-cdc-include-tables=app.*,crm.*`.

### D. Specific tables across databases

```bash
"$MYDUMPER" "${COMMON[@]}" \
  --database=app,crm --tables-list=app.orders,app.customers,crm.contacts
```

CDC selection: `duckdb-cdc-include-tables=app.orders,app.customers,crm.contacts`.

Mydumper coordinates the global read lock, binlog position capture, and consistent snapshots of all dump threads. It releases the synchronization lock when safe; transactional DML can then continue while rows are exported. DDL protection can last longer. FTWRL may wait for other operations and block writes/commits; a fixed short pause is not guaranteed.

Do not use `NO_LOCK`, disable DDL protection, manually unlock after a guessed sleep, or automatically kill production queries to establish P0. `--trx-tables` assumes selected tables are transactional; do not silently skip a nontransactional selected table.

`--source-data=0` records source coordinates while leaving native replication reset/change/start actions disabled. Keep this value and verify that all three native replication action flags in the completed metadata are zero; do not enable myloader's native replication setup.

## 6. Validate the dump and preserve P0

Require a successful mydumper exit and review the log. Then check:

```bash
test -f "$DUMP/metadata"
test ! -e "$DUMP/metadata.partial"
```

These checks are necessary but do not replace checking the tool exit status and log. Do not bootstrap from an interrupted or inconsistent dump.

Inspect the **active, non-commented** coordinates in the metadata `[source]` section. Example only:

```ini
[source]
SOURCE_LOG_FILE = "source-bin.000123"
SOURCE_LOG_POS = 456789
myloader_exec_reset_replica = 0
myloader_exec_change_source = 0
myloader_exec_start_replica = 0
```

For this example, P0 is `source-bin.000123:456789`. Substitute your actual values later. Do not use a commented example, an executed GTID set, or upstream coordinates from a different server. The CDC plugin uses file/position, not GTID auto-position.

Version v1.0.19-1 can contain more than one `[config]` section. Do not treat the whole file as an arbitrary strict INI file or extract the first occurrence of a commented `SOURCE_LOG_*` line.

Retain together:

- the original dump, metadata, mydumper log, and tool version/package details;
- the source endpoint/server ID and exact selected table inventory;
- the intended CDC allowlist and P0.

Hash all dump files, keeping the checksum file **outside** the dump directory:

```bash
(
  cd "$DUMP"
  sha256sum -- * > /srv/cdc/export-p0.sha256
)
```

The selected-name restrictions and INSERT output produce ordinary flat files in this workflow. If exporting another layout, build a manifest that covers every payload file too. Store the manifest in the protected backup location. It detects changes relative to the trusted manifest, not malicious replacement of both files and manifest.

**Do not take a new `SHOW MASTER STATUS` after dump and call it P0.** Doing so can skip changes made during the export. Do not add or subtract one from the saved position.

## 7. Prepare DuckDB schemas on the target

Keep CDC OFF. Verify the target is empty and there is no old checkpoint/spool/journal state for this bootstrap.

Use database and table schema files from **this dump**, not a later source `SHOW CREATE TABLE`. For case D, the relevant files include:

```text
app-schema-create.sql
app.orders-schema.sql
app.customers-schema.sql
crm-schema-create.sql
crm.contacts-schema.sql
```

Copy the schema files to a separate review directory, leaving the original dump unchanged. Review the database definitions and adapt each table's **table option** from `ENGINE=InnoDB` to `ENGINE=DuckDB`.

Do not run a global `sed` replacement: the same text can occur in string defaults or comments. Do not change column order/types or silently discard PRIMARY KEYs, UNIQUE/FK/CHECK semantics, generated columns, or unsupported features. Non-unique secondary indexes follow the storage engine's existing behavior; this workflow does not add physical secondary-index support.

Execute reviewed CREATE DATABASE/CREATE TABLE statements **through MariaDB on the target**, not directly through DuckDB. For example, with a separately protected MariaDB client defaults file:

```bash
mariadb --defaults-file=/srv/cdc/target-client.cnf \
  < /srv/cdc/target-schema/app-schema-create.sql
mariadb --defaults-file=/srv/cdc/target-client.cnf --database=app \
  < /srv/cdc/target-schema/app.orders-schema.sql
mariadb --defaults-file=/srv/cdc/target-client.cnf --database=app \
  < /srv/cdc/target-schema/app.customers-schema.sql

mariadb --defaults-file=/srv/cdc/target-client.cnf \
  < /srv/cdc/target-schema/crm-schema-create.sql
mariadb --defaults-file=/srv/cdc/target-client.cnf --database=crm \
  < /srv/cdc/target-schema/crm.contacts-schema.sql
```

Check every command's exit status and relevant warnings. Compare source/dump definitions with the actual target column metadata and PRIMARY KEY composition/order, and confirm `ENGINE=DuckDB`. Do not proceed on an unsupported or silently altered schema.

Create the selected databases explicitly: CDC does not bootstrap them through CREATE DATABASE events. Do not rename the destination database or use myloader's database-remapping option for this procedure.

## 8. Restore data only with myloader

Create `/srv/cdc/target-myloader.cnf` with mode 0600. Local socket example:

```ini
[client]
protocol=socket
socket=/run/mysqld/mysqld.sock
user=snapshot_loader
password="REPLACE_IN_PRIVATE_FILE"
```

For a remote target, use `host`, `port`, and `protocol=tcp` in `[client]`, with `ssl-mode=VERIFY_IDENTITY` and `ca` under `[myloader]`. Add `cert` and `key` if required. The loader needs appropriate CREATE/INSERT/SELECT/metadata privileges; myloader's default `SQL_LOG_BIN=0` also requires the corresponding MariaDB privilege, such as BINLOG ADMIN. Establish grants with the DBA.

After transferring the dump and its trusted checksum file if necessary, verify the original files:

```bash
(
  cd "$DUMP"
  sha256sum -c /srv/cdc/export-p0.sha256
)
```

Restore only after checks succeed:

```bash
"$MYLOADER" --defaults-file=/srv/cdc/target-myloader.cnf \
  --directory="$DUMP" --threads=4 \
  --no-schemas --skip-create-database --skip-triggers --skip-post \
  --skip-indexes --skip-constraints \
  --source-data=0 --checksum=skip --drop-table=NONE \
  --queries-per-transaction=10 --max-transaction-size=64 \
  --set-names=utf8mb4 --verbose=2 \
  --logfile=/srv/cdc/export-p0-myloader.log
```

This skips schema/post-processing jobs, not the PRIMARY KEYs already created on target. Myloader checksums are skipped because the engine schema is adapted; therefore file integrity and logical verification must be handled separately. Do not use IGNORE, REPLACE, DROP/TRUNCATE, `--ignore-errors`, or automatic native replication startup to force a restore to appear successful.

Wait for all loader threads to finish. Check exit status/logs, target schemas, and row counts against the per-table `rows` in **P0 metadata**, not against the source while it is still changing. A row-count match alone does not prove all values match.

Keep CDC OFF if restore fails. Do not repeat import over partial data; preserve artifacts and arrange a separately approved recovery/re-bootstrap procedure.

## 9. Configure CDC with the saved point and matching selection

Use a protected target server option file. The following is for **case D**; replace all placeholders before restarting:

```ini
[mariadbd]
plugin-maturity=stable
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so
duckdb-dml-in-batch=ON
duckdb-cdc-enabled=OFF

duckdb-cdc-source-host=oltp-primary.example.net
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="REPLACE_IN_PROTECTED_CONFIG"
duckdb-cdc-source-tls-ca=/etc/mysql/tls/source-ca.pem
duckdb-cdc-server-id=112405

duckdb-cdc-include-tables=app.orders,app.customers,crm.contacts
duckdb-cdc-stream=app-crm-bootstrap-001
duckdb-cdc-source-file=SNAPSHOT_BINLOG_FILE
duckdb-cdc-source-position=SNAPSHOT_BINLOG_POSITION
duckdb-cdc-spool-directory=/var/lib/mysql/duckdb_cdc_app_crm_001

duckdb-cdc-apply-hold=OFF
duckdb-cdc-inject-workers=1
duckdb-cdc-apply-pipeline=OFF
duckdb-cdc-apply-accumulate=OFF
duckdb-cdc-native-decode=OFF
duckdb-cdc-checkpoint-wal-bytes=0
duckdb-cdc-vacuum-every=0
duckdb-cdc-vacuum-swap=OFF
duckdb-cdc-vacuum-online=OFF
duckdb-cdc-reader-max-tps=0
```

The position placeholder must be replaced with an **integer from metadata**. Engine loading is assumed to be configured already; do not duplicate its named load. Add CDC's named load only once. Adapt the allowlist to the exact alternative chosen in step 2, and do not set `duckdb-cdc-database` alongside it.

Use a dedicated CDC account with `REPLICATION SLAVE`, verified TLS, and supported `mysql_native_password` authentication, not the backup account. Its server ID must be unique. CA/client certificate paths are on the target and must be readable by the service. The new spool belongs to that service and must have private permissions and sufficient free space. Source binlog retention must still cover P0.

Use a conservative profile for initial acceptance. In particular, do not copy a database-mode tuning profile with active `vacuum_swap` into an `include_tables` stream: that combination is currently rejected.

Ensure this operator configuration is read after the packaged engine configuration. Apply startup configuration through an explicitly scheduled target restart. Verify plugin status, retained snapshot data, effective P0/selection, and disabled runtime:

```sql
SELECT @@global.plugin_maturity;
SELECT PLUGIN_NAME, PLUGIN_STATUS, UPPER(PLUGIN_MATURITY) AS PLUGIN_MATURITY
FROM information_schema.PLUGINS
WHERE PLUGIN_NAME IN ('DUCKDB', 'DUCKDB_CDC');

SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc_%';
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
```

Expect policy `stable`, both plugins ACTIVE/STABLE, CDC disabled, state STOPPED, and no error. Confirm the effective file/position equals P0. Then enable explicitly:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
SELECT stream,sequence,file,position FROM _duckdb_cdc.checkpoints;
```

Startup is asynchronous. Do not create the checkpoint manually or set GTID history as a substitute. The plugin creates the new stream's initial checkpoint from P0 and subsequently resumes from its saved state.

Do not change P0, source endpoint, database selection, or the selected table set on restart. These are bound to the stream identity. A different snapshot/selection is not made valid by deleting the old checkpoint or spool.

## 10. Verify catch-up before accepting the replica

For a deterministic final comparison:

1. Quiesce source writers and wait for open write transactions to finish.
2. Record a final committed boundary **P1**, distinct from the saved bootstrap P0. If necessary, make an explicit control commit in a selected table before recording the source position, rather than using a tail consisting only of rotation metadata.
3. Wait for applied coordinates and the durable checkpoint to reach P1. Confirm no CDC error, metrics ready, zero pending/buffered records, and an idle committer.
4. Compare counts, PRIMARY KEYs, and every selected row using stable PK ordering and type-appropriate normalization/hashes.
5. Test another source transaction and a scheduled restart without re-importing the snapshot; only then complete acceptance and release the DDL freeze within the supported DDL contract.

`received=applied`, lag=0, or completed staging alone does not prove durable catch-up. Unselected tables are not expected to match. The [sysbench snapshot runbook](cdc-sysbench-bootstrap.md) contains a full-row hash example for its specific schema; other schemas need explicit handling of NULL, binary, decimal, temporal, charset, and CHAR-padding behavior.

This workflow does not require Python. It also does not provide the helper's automatic preflight, integrity manifest generation, schema transformation/validation, or state/rerun guards: the operator is responsible for every check above.

## Validation scope

Direct commands using the pinned package were checked locally on MariaDB 13.2.2 / Linux x86_64: **26 checks passed** for all four selection alternatives, exact selected table metadata, completed dump coordinates, direct data-only myloader restore, and filtered CDC replay across `app`/`crm` including an excluded table in the same source transaction. Results: `/tmp/cdc-plugin-c6lpwxcc/manual-dump-summary.json`.

The bootstrap helper was not used in that check; an isolated test fixture orchestrated the tool/server processes. The runner is a retained temporary script (`/tmp/cdc_manual_dump_check.StbcKI/check.py`), not a permanent regression target in this repository. Tables in this particular check used INT/VARCHAR with PRIMARY KEYs. This is not certification of arbitrary MariaDB DDL, large datasets, minimal grants, RPM packages, or every SDK/OS combination.

Related documents:

- [CDC replica configuration and filtering rules](cdc-replica-setup.md).
- [Helper-based sysbench initial snapshot](cdc-sysbench-bootstrap.md).
- [CDC test entry points and validation limits](cdc-python-tests.md).
