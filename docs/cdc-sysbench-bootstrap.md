# Bootstrap a DuckDB CDC replica from a sysbench snapshot

This runbook copies an initial sysbench `oltp_read_write` dataset from an InnoDB MariaDB source to a MariaDB replica using the DuckDB storage engine, then starts the separate DuckDB CDC plugin.

The external helper, [`cdc/bootstrap.py`](../cdc/bootstrap.py), has two commands: **`dump` and `load`**. It does not install software, restart MariaDB, enable CDC, delete existing data, or reset checkpoints or spool files.

Python is not required for snapshot creation. For a manual procedure covering complete databases or selected tables, see [Create a mydumper snapshot for CDC](cdc-mydumper-snapshot.md). This runbook describes the optional helper-based sysbench workflow.

The consistency rule is:

```text
replica = snapshot at P0 + source transactions after P0
```

`P0` is the binary log file and position recorded by the consistent mydumper snapshot. Starting CDC later is safe as long as the required source binlogs remain available.

## 1. Prerequisites and supported scope

On the machine running the helper, provide:

- Python **3.11 or later**;
- the `mariadb` client in `PATH`;
- `dpkg-deb`, `gh`, and `sha256sum`;
- sysbench if preparing or running the example workload there.

The pinned tool package in this runbook supports **Ubuntu 24.04 noble / amd64 only**. Its runtime dependencies must already be available. The helper does not select another package or fall back to a distribution-provided mydumper.

The source must:

- be the MariaDB server whose local binlog CDC will read;
- have binary logging enabled, a valid server ID, and `ROW/FULL/CRC32` binlog settings;
- use these settings in existing writer sessions, not just global defaults;
- have the same `lower_case_table_names` as the target;
- retain all required binlogs throughout **dump, load, and catch-up**, with additional headroom.

The target must already have a matching engine/CDC pair loaded. `DUCKDB_CDC` must be ACTIVE as a plugin, but **`duckdb_cdc_enabled=OFF` and CDC state STOPPED**. ACTIVE does not mean replication is running. See [CDC replica setup](cdc-replica-setup.md).

Use a **new stream and a separate empty spool directory on the target**. Existing checkpoints, DDL intents, or recovery state require manual reconciliation. The target database must be absent or contain only matching empty DuckDB tables. Do not run independent writers, DDL, or a native MariaDB replication applier against those target tables.

The helper dumps the **entire specified database**, without row filtering. Every object must be an InnoDB base table with a primary key; views are not supported. Database and table names must match ASCII `[A-Za-z_][A-Za-z0-9_$]{0,63}`. Foreign keys, additional UNIQUE constraints, CHECK constraints, generated columns, partitions, ENUM/SET columns, and decimal precision above 38 are rejected. Constraints are not silently removed to make a schema loadable.

**Freeze source DDL from preparation through final validation.** The `--ddl-frozen` flag acknowledges this operator responsibility; it does not acquire or enforce a lasting DDL lock. Source DML may continue after snapshot synchronization. FTWRL can delay commits while the dump threads establish their snapshots; no fixed pause duration is guaranteed.

Do not purge required binlogs, run `RESET MASTER`, replace the source, or change the source endpoint or table selection during bootstrap.

## 2. Obtain the pinned GitHub release package

Run commands from the repository checkout unless stated otherwise. First arrange for `/srv/cdc` to exist, be owned by the helper operator, and have mode **0700**. The following paths are examples; adjust them consistently.

Do **not** create `/srv/cdc/sbtest-p0`: `dump` must create this new working directory itself.

```bash
umask 077
mkdir -m 700 /srv/cdc/tools

gh release download v1.0.19-1 --repo mydumper/mydumper \
  --pattern mydumper_1.0.19-1.noble_amd64.deb --dir /srv/cdc/tools

printf '%s  %s\n' \
  067ac512ae2db2a888e8cc9755adfb817976d041f0daee3d480e1f7002dd4fba \
  /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb | sha256sum -c -
```

**Continue only if SHA256 verification succeeds.** Extract the package without installing it system-wide:

```bash
dpkg-deb -x /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb /srv/cdc/tools/root
/srv/cdc/tools/root/usr/bin/mydumper --version
/srv/cdc/tools/root/usr/bin/myloader --version
```

Both tools must come from **v1.0.19-1**. For every action, the helper verifies the package SHA256, hashes both executables against the package contents, and checks their versions. A matching version string alone is insufficient. Do not mix these executables with another mydumper/myloader found in `PATH`.

## 3. Configure separate credentials

### Helper connection files

Create `/srv/cdc/source.cnf` and `/srv/cdc/target.cnf`, owned by the helper operator, with mode **0600**. Use a protected editor; do not put real passwords in command arguments or shell history.

These files use the helper's **literal INI format**, not arbitrary MariaDB defaults-file syntax:

- exactly one `[client]` section;
- no DEFAULT section or include directives;
- only `host`, `port`, `socket`, `user`, `password`, `ssl-ca`, `ssl-cert`, and `ssl-key` are accepted;
- values are literal: **do not enclose them in quotes**.

Example source connection:

```ini
[client]
host=oltp-primary.example.net
port=3306
user=snapshot_backup
password=REPLACE_IN_PRIVATE_FILE
ssl-ca=/srv/cdc/source-ca.pem
```

The source connection must use TCP and a CA certificate. The hostname must match the server certificate. The helper enforces certificate verification. Add `ssl-cert` and `ssl-key` for mutual TLS if required.

Example target connection over a local Unix socket:

```ini
[client]
socket=/run/mysqld/mysqld.sock
user=snapshot_loader
password=REPLACE_IN_PRIVATE_FILE
```

For a remote target, replace `socket` with `host`, `port`, and `ssl-ca`, plus client certificates if required. TCP without TLS is not accepted. Do not combine socket and host/port settings.

The helper creates temporary private defaults files, explicitly selects TCP or socket transport, and translates TLS settings for mydumper/myloader. Do not add tool-specific `ca`, `cert`, `key`, or `ssl-mode` keys to the input files.

The backup account needs SELECT access to the database, metadata/binlog inspection privileges, and the privileges required for consistent backup locking, including RELOAD and BINLOG MONITOR where applicable to the MariaDB version. The loader needs database/table creation, INSERT, metadata/count queries, and CDC status access. Myloader's default `SQL_LOG_BIN=0` also requires the corresponding MariaDB administrative privilege, such as BINLOG ADMIN. Have the DBA determine the grants; a minimal privilege set was not separately tested.

### CDC runtime credentials

Use a **separate CDC reader account** with `REPLICATION SLAVE`, TLS, and the supported `mysql_native_password` authentication. Do not give the runtime reader the backup account's broader privileges.

Prepare a protected target server configuration that is read before the generated bootstrap configuration:

```ini
[mariadbd]
plugin-maturity=stable
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so
duckdb-dml-in-batch=ON
duckdb-cdc-enabled=OFF
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="REPLACE_IN_PROTECTED_SERVER_CONFIG"
duckdb-cdc-source-tls-ca=/srv/cdc/source-ca.pem
duckdb-cdc-server-id=112405
```

The reader's server ID must be unique among the source and other replicas/readers. Certificate paths in this file are paths **on the target**, readable by the MariaDB service. A private operator directory may not be accessible to that service; arrange a suitable protected location and directory permissions.

The engine and CDC plugin descriptors declare STABLE maturity, so no relaxation to gamma or experimental is required. This label does not replace the validation and limitations described below.

This is a normal MariaDB server option file, unlike the helper's literal INI files. Use appropriate permissions, for example root ownership and service-group read access with mode 0640. The engine should already be loaded through its normal package configuration; do not duplicate its named load. Do not configure legacy `duckdb-cdc-database` alongside the generated `duckdb-cdc-include-tables` setting.

## 4. Prepare the sysbench source dataset

Create a new `sbtest` database and a dedicated workload account through your normal administrative procedure.

Create `/srv/cdc/sysbench.cnf` with mode 0600. It is a **sysbench configuration file**, with no `[client]` section. For example:

```ini
mysql-host=oltp-primary.example.net
mysql-port=3306
mysql-user=bench
mysql-password=REPLACE_IN_PRIVATE_FILE
mysql-db=sbtest
```

Add the TLS options supported by your installed sysbench when required. This is not a helper connection file.

Prepare a small dataset, then run writes in a separate terminal:

```bash
sysbench --config-file=/srv/cdc/sysbench.cnf oltp_read_write \
  --tables=2 --table-size=2000 --auto-inc=off --mysql-storage-engine=InnoDB prepare

sysbench --config-file=/srv/cdc/sysbench.cnf oltp_read_write \
  --tables=2 --table-size=2000 --auto-inc=off --threads=4 --time=600 --rate=100 run
```

Start the DDL freeze after `prepare`. The workload can continue during dump and load. Leave the source schema as `ENGINE=InnoDB`: the helper creates the target tables from the dump's DDL, changing only the table engine option after validation. Do not use a global text replacement on SQL.

This example has **4,000 rows total**, not an 80-million-row performance workload. A larger experiment must use an explicitly agreed size in both commands, on a new database/bootstrap. Do not run sysbench `cleanup` on an active stream.

## 5. Create the snapshot

```bash
python3 -B cdc/bootstrap.py dump \
  --source-config /srv/cdc/source.cnf --target-config /srv/cdc/target.cnf \
  --tools-dir /srv/cdc/tools/root/usr/bin \
  --tools-package /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb \
  --database sbtest --work-dir /srv/cdc/sbtest-p0 \
  --ddl-frozen --threads 4 --rows 100000 --min-free-gib 10
```

The dump uses FTWRL, transactional snapshots, INSERT output with column names, hexadecimal binary values, UTC, and utf8mb4. No spool directory is needed for this command.

Require all of the following before loading:

- successful command exit;
- no unresolved errors in `mydumper.log`;
- completed `dump/metadata`, not just `metadata.partial`;
- `manifest.json` with state **`dumped`** and the snapshot's `p0` coordinates.

**Only the dump metadata defines P0.** Do not substitute a later `SHOW MASTER STATUS` result or add/subtract one from its position.

The manifest records SHA256 values for every dump file, including metadata, schema, and data chunks. The helper reads the dump to hash it after export and again before loading; account for this additional sequential I/O.

## 6. Load the snapshot into DuckDB

Arrange a new, empty, protected spool directory **on the target**, owned by the MariaDB service. The example below uses `/srv/cdc/spool/sbtest-bootstrap`; the service must be able to traverse its parent directories. The helper neither creates nor clears the spool directory, and the target need not be the machine running the helper.

```bash
python3 -B cdc/bootstrap.py load \
  --source-config /srv/cdc/source.cnf --target-config /srv/cdc/target.cnf \
  --tools-dir /srv/cdc/tools/root/usr/bin \
  --tools-package /srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb \
  --database sbtest --work-dir /srv/cdc/sbtest-p0 \
  --ddl-frozen --threads 4 --rows 100000 --min-free-gib 10 \
  --spool-directory /srv/cdc/spool/sbtest-bootstrap --stream sbtest-bootstrap
```

`--stream` defaults to `<database>-bootstrap`. An absolute `--spool-directory` is required for `load`. `--min-free-gib 10` checks available space on the working directory's filesystem; it is not a size estimate for the dump, target database, WAL, or spool. Plan capacity on all machines separately.

Before writing target data, the helper checks P0 retention, the source inventory, and the complete dump file set and hashes. It creates DuckDB tables through MariaDB using schema files from **this dump**, then checks column metadata and the primary key. Unsupported schemas cause an error rather than silent constraint removal or type changes.

Myloader imports data only: no schema recreation, secondary-index/post-processing jobs, triggers, routines, events, or native replication startup. It uses `drop-table=NONE`; failures are not hidden with INSERT IGNORE or REPLACE. The procedure does not add secondary-index capabilities to the DuckDB engine.

Automatic myloader checksum verification is skipped because the target uses an adapted engine schema. File integrity is checked separately, and final logical data verification remains mandatory.

After load, the helper checks table row counts against the snapshot metadata while CDC remains OFF. Successful output includes:

| Artifact | Meaning |
|---|---|
| `manifest.json`, state `loaded` | Snapshot loading and the helper's checks completed |
| `myloader.log` | Restore output |
| `cdc-bootstrap.cnf`, mode 0600 | P0, selection, stream/spool, and conservative CDC settings |

**`loaded` is not a full logical data comparison and does not mean CDC is running.**

## 7. Configure and start CDC explicitly

The generated `cdc-bootstrap.cnf` contains source host/port, P0, `duckdb-cdc-include-tables=sbtest.*`, the stream/spool, and baseline flags. It deliberately contains **no replication username/password, TLS certificates/CA/key, or plugin-load settings**. Keep those in the separate protected configuration from step 3.

Transfer the generated file to a target configuration directory that MariaDB actually reads, with suitable ownership and permissions. Ensure it is read **after** the credentials/plugin configuration. No later option file should enable CDC or change the stream binding.

The generated baseline is:

- `enabled`, `apply-hold`, `apply-pipeline`, `apply-accumulate`, `native-decode`, `vacuum-swap`, and `vacuum-online`: OFF;
- `inject-workers`: 1;
- `checkpoint-wal-bytes`, `vacuum-every`, and `reader-max-tps`: 0.

These names have the `duckdb-cdc-` prefix in the generated file. Adopt a performance profile separately, after accepting the bootstrap.

Perform an **explicitly scheduled target restart** using the installation's normal service procedure. The helper has no `start` or `verify` commands. Before enabling CDC, verify the preserved snapshot, active plugins, effective endpoint/P0/selection/stream/spool, and disabled runtime:

```sql
SELECT PLUGIN_NAME, PLUGIN_STATUS FROM information_schema.PLUGINS
 WHERE PLUGIN_NAME IN ('DUCKDB','DUCKDB_CDC');
SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc_%';
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
```

Expect enabled=0, state STOPPED, an empty error, and source file/position matching the manifest's P0 exactly. Do not create a checkpoint manually.

Only then enable CDC:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
SELECT stream,sequence,file,position FROM _duckdb_cdc.checkpoints;
```

Connection establishment and checkpoint creation are asynchronous; repeat the checks as needed. Do not use early capture for this procedure: `apply_hold` is a testing control, **not a bootstrap barrier**. CDC must remain OFF until loading and initial verification complete.

## 8. Validate catch-up at P1

Stop sysbench and other source writers, and wait for open write transactions to finish. With the source quiescent, record a final **committed transaction boundary P1**. Normally this is the file/position from `SHOW MASTER STATUS` after the last transaction. If the tail consists only of rotation metadata, an explicit control commit in a selected table can establish a transaction boundary before recording P1. Do not replace the saved bootstrap P0 with P1.

Wait for all of the following:

- CDC state RUNNING, `source_connected=1`, `metrics_ready=1`, and no error;
- applied file/position reaching P1;
- the stream's **durable checkpoint** in `_duckdb_cdc.checkpoints` reaching the same point;
- pending records/bytes and buffered records/bytes equal to zero;
- `Duckdb_cdc_committer_phase=IDLE`.

`received=applied`, staging completion, or lag=0 alone is insufficient. Across rotations, compare ordered file/position pairs, not position numbers alone.

### Compare every sysbench row

At quiescent P1, compare counts, primary keys, and **all values** in both tables. Counts alone do not prove equality.

Create separate protected **MariaDB client defaults files** `/srv/cdc/source-verify.cnf` and `/srv/cdc/target-verify.cnf`, including verified TLS and explicit `protocol=tcp` for TCP connections, or an explicit socket path for local connections. This also avoids accidentally using a local default socket when the host is `localhost`. Do not pass the helper's literal INI files directly to the client: the helper normally performs their quoting and option conversion.

For the standard sysbench schema, where `c` and `pad` are NOT NULL:

```bash
set -euo pipefail
for node in source target; do
  for table in sbtest1 sbtest2; do
    mariadb --defaults-file="/srv/cdc/${node}-verify.cnf" \
      --batch --raw --skip-column-names --skip-reconnect --default-character-set=utf8mb4 \
      --execute="SET SESSION time_zone='+00:00'; SET SESSION sql_mode=''; SELECT CONCAT(id,':',k,':',HEX(c),':',HEX(pad)) FROM sbtest.${table} ORDER BY id" \
      | sha256sum > "/srv/cdc/${node}-${table}-p1.sha256"
  done
done

diff /srv/cdc/source-sbtest1-p1.sha256 /srv/cdc/target-sbtest1-p1.sha256
diff /srv/cdc/source-sbtest2-p1.sha256 /srv/cdc/target-sbtest2-p1.sha256
```

Require matching source/target hashes for each table and check every command's exit status. HEX avoids ambiguity from tabs/newlines; numeric id/k values and PK ordering make the stream deterministic for this schema. Matching session settings normalize CHAR padding. Other schemas need explicit NULL markers and suitable binary, decimal, and temporal normalization. Dump SQL text and DDL hashes are not canonical row values.

Row counts immediately after load are compared with **P0 metadata**, not with a source still accepting writes.

After P1 matches, test new source transactions and a scheduled restart without reloading the snapshot. Complete acceptance and release the DDL freeze within CDC's supported DDL contract. Preserve the original P0 configuration: subsequent recovery uses the durable checkpoint and spool.

## 9. Failure handling

On failure, leave CDC OFF and preserve the working directory, dump, manifest, tool/server logs, and target/spool state for investigation.

The manifest progresses through:

```text
dumping → dumped → loading → loaded
```

Failures during an active phase can produce `failed_dumping` or `failed_loading`. An early rejection may leave the previous state unchanged or create no manifest.

There is **no automatic resume or reload**. `load` accepts only `dumped` state and refuses nonempty target tables. Do not retry import over partial rows, reset checkpoint/spool, delete artifacts, or use DROP/TRUNCATE to bypass an error. A partial load or unavailable P0 needs a separately approved re-bootstrap decision, not a jump to the current source position.

## 10. Repeat the isolated tests

```bash
python3 -B mysql-test/duckdb/cdc_bootstrap_test.py

CDC_TEST_MYDUMPER_DIR=/srv/cdc/tools/root/usr/bin \
CDC_TEST_MYDUMPER_PACKAGE=/srv/cdc/tools/mydumper_1.0.19-1.noble_amd64.deb \
CDC_TEST_PLUGIN=/path/to/matching/ha_duckdb.so \
CDC_TEST_CDC_PLUGIN=/path/to/matching/duckdb_cdc.so \
CDC_TEST_SOURCE_BINARY=/path/to/source/mariadbd \
CDC_TEST_TARGET_BINARY=/path/to/matching/target/mariadbd \
CDC_TEST_PORT_BASE=25491 \
python3 -B mysql-test/duckdb/cdc_bootstrap_integration.py
```

Provide matching module/server paths and free adjacent test ports. The integration script manages its own processes and datadirs and retains artifacts; it does not operate the system service. See the [CDC test guide](cdc-python-tests.md) for maintained test entry points; recorded bootstrap coverage and remaining limits are listed below.

### Recorded validation and limits

Local validation on **2026-12-06, MariaDB 13.2.2 / Linux x86_64** passed **29 unit tests and 145 integration checks**. Results: `/tmp/cdc-plugin-3p5tz5h6/summary.json`.

The integration run covered:

- two 2,000-row sysbench tables with standard secondary-index definitions and an additional typed edge table;
- source writes during dump/load and an open transaction crossing P0;
- real binlog rotation after dump;
- rejection of a modified data chunk and a repeated load;
- an actual target restart reading the generated configuration;
- baseline catch-up, then pipeline/native decode and supported fallback;
- SIGKILL of the owned target during a checkpoint-blocked flush, recovery, and another restart without duplicate replay;
- complete canonical row comparisons and durable checkpoint checks.

This is a small functional smoke test, **not** the original 80-million-row workload, production certification, or a full SDK/OS/fault matrix. Helper/myloader process-kill recovery, loss of P0 during load, minimal privilege grants, RPM tool packages, and large backpressure workloads were not exercised. A successful post-load row-count check is not a substitute for final logical verification at P1.
