# DT Python tests

Description of the `mysql-test/duckdb/cdc*.py` files for the separate modules/packages of the engine `ha_duckdb.so` and the daemon `DUCKDB_CDC` in `duckdb_cdc.so`. Both use the exact version `2.0.1-3` from `VERSIONS` and must match the target MariaDB SDK/server. A standalone plugin checkout uses the installed engine SDK through `find_package(duckdb-engine CONFIG REQUIRED)` and does not need the engine sources. Implementation status and open release gates are in the [separation plan](dt-plugin-separation-plan.md). The historical baseline counts below do not mean a fresh pass of the split version.

The set is divided into unit/mock tests, functional integration tests, fault/recovery tests, package smoke and a separate load harness. This is not a single automatic test runner; the Python files are run explicitly.

## 1. Contents of the set

### Helpers and unit/mock tests — without MariaDB servers

| File | Purpose |
|---|---|
| [cdc_benchmark_stats.py](../mysql-test/duckdb/cdc_benchmark_stats.py) | Helper parser for sysbench stdout/stderr: transactions/TPS, query counters, retries and validation errors. MySQL counter mode accounts for successful zero-affected DML being moved to OTHER. Contains no test run of its own. |
| [cdc_benchmark_stats_test.py](../mysql-test/duckdb/cdc_benchmark_stats_test.py) | Unit tests of the parser: counter conservation, zero-affected DML, retry prefixes, errors/incomplete reports. 19 tests in the baseline. |
| [cdc_benchmark_reuse_test.py](../mysql-test/duckdb/cdc_benchmark_reuse_test.py) | Unit/mock tests of the `--reuse` preflight: allowed profile, hashes/checkpoint, command adjustment and absence of bootstrap/load. Reads the AST of the sibling `cdc_benchmark.py`, does not run sysbench/MariaDB. The current set is 10 tests, including refusal of legacy bundled fixtures. |
| [cdc_shutdown_order_gdb_test.py](../mysql-test/duckdb/cdc_shutdown_order_gdb_test.py) | Seven unit tests of the exact checkpoint DELETE predicate, timeout diagnostics and handling of GDB events/EOF. Reads the Gdb class through the AST, does not import the runnable integration script and needs no GDB/server. Included in the fast CI unit step. |
| [cdc_source_head_test.py](../mysql-test/duckdb/cdc_source_head_test.py) | Eight mock checks of `source_head`: bootstrap floor, rotation metadata, trimming only a recognized metadata tail. Does not allow an unknown or transactional event to be hidden. This is its own main, not a unittest TestCase. |

[cdc_bootstrap_test.py](../mysql-test/duckdb/cdc_bootstrap_test.py) checks the external `cdc/bootstrap.py`: metadata P0, repeated `[config]` of the pinned release, refusal on ambiguous coordinates, safe ENGINE replacement, protected configs, explicit TCP/socket transport, PK, SHA256 data chunks and failure/rerun states. Run: `python3 -B mysql-test/duckdb/cdc_bootstrap_test.py`; 29 tests without servers.

Importing the shared fixture can create an empty `/tmp/cdc-plugin-*`; by itself it does not start servers.

### Functional integration and fault/recovery tests

All the listed files use the shared fixture `cdc_plugin_integration.py`.

| File | What it checks | Final JSON in the artifacts directory |
|---|---|---|
| [cdc_staged_apply_integration.py](../mysql-test/duckdb/cdc_staged_apply_integration.py) | Staged/pipeline/accumulate/native paths, snapshot visibility, position/background checkpoint, copy-and-swap/online compaction, also next to a table with a column named rowid (`onlinerowid`) and with the copy of an interrupted compaction (`onlineinterrupted`), and crash/failure cases. Takes a scenario name; without an argument runs all scenarios in separate fixtures. Test-hook scenarios need matching modules built with `DUCKDB_CDC_TEST_HOOKS=ON`; this is not the production default. | `staged-<scenario>-summary.json` |
| [cdc_plugin_integration.py](../mysql-test/duckdb/cdc_plugin_integration.py) | Both the shared fixture and a standalone legacy DT test. Creates a source InnoDB/target DuckDB, checks OFF/ON, DML, transaction/checkpoint, rotation, target crash/replay, source availability/reconnect, TLS/row-image rejection, DDL barriers, unresolved intent and DT unload. Exports SQL/status/drain/server helpers. | `summary.json` |
| [cdc_table_filter_integration.py](../mysql-test/duckdb/cdc_table_filter_integration.py) | Qualified allowlist of several databases, selected/excluded/mixed DML, checkpoint-only skip, target crash/replay, identity mismatch, case mode, MINIMAL rejection, a selected DDL rejection scenario and a restart with a full spool (`--full-spool`: case mismatch and an unavailable source are reported before anything is applied, then the backlog drains). Without arguments also runs isolated child scenarios. | `table-filter-summary.json` for each fixture |
| [cdc_table_filter_ddl_integration.py](../mysql-test/duckdb/cdc_table_filter_ddl_integration.py) | Selected/excluded DDL, qualified/default scope, rename boundaries, unsupported ALTER, prior-DML prefix, prepared/done/unmarked crash windows, ambiguous ALTER, case folding, source verification before journal replay and lock waits in include_tables mode: a journal lock taken before a selected ALTER arrives, a lock on checkpoints or the journal when the data transfer is enabled. Without arguments also runs child scenarios. | `table-filter-ddl-summary.json` for each fixture |
| [dt_rename_swap_integration.py](../mysql-test/duckdb/dt_rename_swap_integration.py) | Tables swapped by one RENAME TABLE: swap between row changes, a chain that takes a name just given up, SIGKILL before the swap, after it and before the checkpoint, a missing service table, a target that refuses one of the renames, concurrent readers, names in different letter case with `lower_case_table_names=1`, random SIGKILLs under load (`DT_IT_SWAP_KILLS`, default 12; a stop with "DDL catalog mismatch" ends this part and is noted in the summary, see the [setup guide](dt-target-setup.md)). | `rename-swap-summary.json` |
| [dt_savepoint_integration.py](../mysql-test/duckdb/dt_savepoint_integration.py) | SAVEPOINT, RELEASE and ROLLBACK TO in source transactions, with one database and with a table list: rollbacks that the source logs and those it does not, nested and repeated names, temporary tables, a rolled back delete with cascades, a restart, a name used again inside a function. | `dt-savepoint-<scenario>-summary.json` |
| [dt_table_change_integration.py](../mysql-test/duckdb/dt_table_change_integration.py) | DDL of transferred tables: about 60 sequences of ALTER, CREATE, LIKE, SELECT, OR REPLACE, DROP, foreign keys, partitions, names outside ASCII, whole databases, tables without a primary key, tables that change their engine while the target is behind and rows that another session of the target holds. After each one the tables, the column definitions and the rows of source and target must be equal. Also the statements that must stop with a reason. | `dt-table-change-<scenario>-summary.json` |
| [dt_big_transaction_integration.py](../mysql-test/duckdb/dt_big_transaction_integration.py) | Transactions above 64 MiB: INSERT, UPDATE, DELETE with a savepoint and a cascade, CREATE TABLE with rows, SIGKILL, OFF and ON in the middle (scenarios `big`, `kill`). Scenario `wide_row`: one row whose change takes 80 MB. Scenario `xa`: XA transactions across a restart, committed, rolled back, in one phase and while the transfer is off. | `dt-big-transaction-<scenario>-summary.json` |
| [dt_table_definition_integration.py](../mysql-test/duckdb/dt_table_definition_integration.py) | CREATE TABLE and ADD COLUMN without a character set or collation when the defaults of source and target differ, tables in latin1, cp1251, sjis and utf16, changes of the character set, an account that does not see the database, a source that is away, another number or order of columns, column names outside ASCII, DDL between changes of several tables, source tables with system versioning or a hidden column. | `dt-table-definition-<scenario>-summary.json` |
| [dt_source_events_integration.py](../mysql-test/duckdb/dt_source_events_integration.py) | Ordinary events of a source: old time formats, a partial row image, stored generated columns, a compressed log, unusual texts before the first start, ALTER in two phases, also a failed one, comments in DDL, a MEMORY table after a restart of the source, a statement larger than `max_allowed_packet` of the target, sequences, compressed columns, RESET MASTER, also when the new log fits the old position, a report of lost changes and a short name of the binary log. | `dt-source-events-<scenario>-summary.json` |
| [dt_skipped_ddl_integration.py](../mysql-test/duckdb/dt_skipped_ddl_integration.py) | DDL that changes no rows is skipped with a note in the log: accounts, views, triggers, routines, indexes, ANALYZE. The rows around it, a dropped unique index that the target still has, and an ALTER that also drops the primary key. | `dt-skipped-ddl-<scenario>-summary.json` |
| [dt_passing_faults_integration.py](../mysql-test/duckdb/dt_passing_faults_integration.py) | Faults that pass without help: a source without free connections, an account with one allowed connection, connections cut during the TLS handshake, and server-wide limits of the target such as `max_statement_time`. | `dt-passing-faults-<scenario>-summary.json` |
| [cdc_ddl_recovery_integration.py](../mysql-test/duckdb/cdc_ddl_recovery_integration.py) | Legacy DDL journal/recovery. Holds table/checkpoint locks and sends SIGKILL to its own target at controlled points of TRUNCATE/ALTER/RENAME; checks recovery or fail-closed on ambiguity. With a finished-DDL marker and a journal row present, a start with a foreign spool identity, a spool directory locked by another process or an unsafe directory must be refused with the marker and the journal untouched. | `ddl-recovery-summary.json` |
| [cdc_spool_group_integration.py](../mysql-test/duckdb/cdc_spool_group_integration.py) | A RAM group before fsync is not visible to the applier/checkpoint; SIGKILL before flush and repeat from the durable cursor; byte/timer triggers, an oversized whole transaction, flush of a completed group on OFF and replay on ON. | `spool-group-summary.json` |
| [cdc_batch_ready_integration.py](../mysql-test/duckdb/cdc_batch_ready_integration.py) | Regression of the serialized-size batch budget: full batches are applied before a long timer even though payload bytes are below the budget; a partial tail keeps waiting, stays durable and is applied exactly once after a restart. | `batch-ready-summary.json` |
| [cdc_active_shutdown_integration.py](../mysql-test/duckdb/cdc_active_shutdown_integration.py) | Five SIGTERM/restart cycles with an active SQL applier and a held checkpoint lock (applier in APPLYING or LOCK_WAIT). Checks a clean exit and exact source/target rows after resume. | `active-shutdown-summary.json` |
| [dt_lock_wait_integration.py](../mysql-test/duckdb/dt_lock_wait_integration.py) | Locks held by other sessions for 6–25 s: `LOCK TABLES _duckdb_cdc.checkpoints WRITE`, `FLUSH TABLES WITH READ LOCK`, `BACKUP STAGE BLOCK_COMMIT`, and on the legacy path also a lock on the tables themselves. Checks LOCK_WAIT with state RUNNING, the `Duckdb_cdc_apply_lock_*` counters, a warning in the log and exact rows after the lock is released; OFF and shutdown during the wait, a lock at enable, DDL with the journal and position locked. Separately: long analytical SELECTs (an aggregate with a join, a three-table join, an open consistent snapshot) during applying cause no LOCK_WAIT at all, applied grows and does not lag behind received for longer than 0.5 s (the threshold does not depend on `duckdb_cdc_spool_group_timeout_ms`, which keeps small writes in memory for up to 1 s); an ALTER that came from the source waits for an open reading transaction and is applied after its COMMIT. | `dt-lock-wait-summary.json` |
| [dt_reader_stop_integration.py](../mysql-test/duckdb/dt_reader_stop_integration.py) | The reader stops at a report of lost changes while two transactions committed before it are still in memory (spool group timeout 60 s). Checks that they are written to the spool and applied before the switch to `ERROR` (received equals applied), the later row is not applied, and a restart stops there again with the same checkpoint (scenario `stop`). Scenario `lock`: the same stop while `LOCK TABLES _duckdb_cdc.checkpoints WRITE` blocks the applier; the applier keeps retrying after the reader has stopped and applies the preceding transactions exactly once after the release. Scenario `hold`: with `duckdb_cdc_apply_hold=ON` the reader error is visible in `Duckdb_cdc_error` while the backlog stays unapplied, and the backlog is applied after the hold is released. Scenario `restart`: `duckdb_cdc_enabled` is switched OFF and ON within 0.3 s while the applier waits for a lock, and later changes still arrive. | `dt-reader-stop-<scenario>-summary.json` |
| [dt_read_ahead_integration.py](../mysql-test/duckdb/dt_read_ahead_integration.py) | Read-ahead of the next batch behind a held backlog. Transactions larger than the batch limit are applied without read-ahead (`Duckdb_cdc_read_ahead_runs` does not grow) and arrive intact; a backlog of small transactions is read ahead. | `dt-read-ahead-summary.json` |
| [dt_foreign_key_cascade_integration.py](../mysql-test/duckdb/dt_foreign_key_cascade_integration.py) | Child rows changed by foreign keys with CASCADE and SET NULL: several levels, a table that references itself, composite and text keys, REPLACE, `foreign_key_checks=0`, renamed, altered and dropped tables, restart and SIGKILL, a missing privilege, a parent or a middle table outside the allowlist, parent and child tables swapped by one RENAME TABLE, also outside the allowlist and with SIGKILL, DDL on the source before and during the first start, a cascade during an online compaction, an account with too few privileges or with `DENY`, names in different letter case, foreign keys read after an unfinished swap, another collation on the target, a large delete with a trigger, and `duckdb_cdc_cascades=OFF`. Without an argument runs all scenarios. | `dt-foreign-key-<scenario>-summary.json` |
| [cdc_shutdown_order_gdb.py](../mysql-test/duckdb/cdc_shutdown_order_gdb.py) | Deterministic lifecycle check. Non-stop GDB stops `Link::Sql` before the exact DELETE on the checkpoint table inside an unfinished transaction; the actual SQL is checked as well. SIGTERM must not let the full teardown pass before the worker is released. Then exit 0, restart, data and checkpoint are checked. | `shutdown-order-gdb-summary.json`, also `gdb-mi.log` |
| [cdc_api_integration.py](../mysql-test/duckdb/cdc_api_integration.py) | Native C API readiness, bounded caller-owned buffers/sentinels, the old N/V snapshot serialization against golden bytes, exact/folded catalog lookup; a missing engine, an old short info and a bad ABI are rejected before workers start; recovery of a matching pair with the data kept. Needs separately built test-only modules, see below. | `api-summary.json` |
| [cdc_fault_recovery_integration.py](../mysql-test/duckdb/cdc_fault_recovery_integration.py) | Filtered source SIGSTOP/SIGCONT/reconnect; two source SIGKILLs with an uncommitted mixed transaction and a rollback check; a combined source/target crash with a durable backlog, target-first startup without the source, the recovery gate and the following exact replay. | `fault-recovery-summary.json` |

[cdc_bootstrap_integration.py](../mysql-test/duckdb/cdc_bootstrap_integration.py) runs a real GitHub-release mydumper/myloader bootstrap of two sysbench tables and a typed edge table under source writes, checks the transaction through P0, rotation, integrity/rerun refusal, the generated config, baseline/pipeline/native/fallback and crash/restart catch-up. It needs `CDC_TEST_MYDUMPER_DIR` and `CDC_TEST_MYDUMPER_PACKAGE`; the other binary/module/port overrides are the shared `CDC_TEST_*`. Commands and results: [sysbench bootstrap](dt-sysbench-bootstrap.md). The final JSON is `summary.json`; the local smoke of 2026-12-06 passed 145 checks; this is not a performance gate.

`drain` in the shared fixture checks not only received=applied, but also the source transaction head, the absence of RAM buffered records and an exact match of rows. The ERROR state can be the expected result of a negative scenario; such a test passes only with the data/checkpoint kept and the required diagnostics.

### Specialized runs

| File | Purpose and difference from the integration suite |
|---|---|
| [cdc_binlog_gate.py](../mysql-test/duckdb/cdc_binlog_gate.py) | Low-level gate of the `BINLOG` → DuckDB path, not an end-to-end DT reader/spool test. It reads the source binary log file itself, forms bundles and, through a persistent SQL session, checks COMMIT/ROLLBACK of data together with a test checkpoint, rejection of ordinary SQL and partial row images. Has its own fixture/constants and does not use the shared `CDC_TEST_*` override mechanism. |
| [cdc_package_smoke.py](../mysql-test/duckdb/cdc_package_smoke.py) | Takes an extracted engine prefix and `--engine-only` or `--cdc-prefix` for a separate pair. Finds the actual modules/config, checks the absence of private Connector/C exports when nm is present and of a dynamic libmariadb dependency when readelf is present, engine-only and opt-in DT startup, runtime OFF, persistence of a row and clean shutdown. Checks STABLE descriptors; see §6. Uses a Unix socket, networking is off. |
| [cdc_benchmark.py](../mysql-test/duckdb/cdc_benchmark.py) | A separate actual-DT sysbench harness: a source and one batched target, or two targets with different batching profiles. Bootstrap, workload, lag/receive/apply samples, source fence, drain, full ordered hashes, retries and clean shutdown. This is a load experiment, not part of the normal functional loop. |

## 2. Dependencies between files

```text
cdc_plugin_integration.py
    ← batch_ready / spool_group / ddl_recovery
    ← active_shutdown / shutdown_order_gdb / source_head_test / lock_wait
    ← cdc_table_filter_integration.py
        ← cdc_table_filter_ddl_integration.py
            ← cdc_fault_recovery_integration.py

cdc_benchmark_stats.py ← cdc_benchmark.py
                      ← cdc_benchmark_stats_test.py
cdc_benchmark.py       ← cdc_benchmark_reuse_test.py (reads the AST)
```

Filtered DDL also imports the shared fixture directly; the fault test imports the shared fixture and both filtered modules. All these siblings must be present in the checkout, not only locally as untracked files.

**Do not import integration scripts for discovery:** `cdc_active_shutdown_integration.py`, `dt_lock_wait_integration.py`, `dt_reader_stop_integration.py`, `dt_rename_swap_integration.py`, `dt_read_ahead_integration.py`, `cdc_spool_group_integration.py`, `cdc_ddl_recovery_integration.py`, `cdc_shutdown_order_gdb.py` run main on import. `cdc_benchmark.py` parses CLI arguments at the top level. Use `--help` only with the argparse entry points of benchmark/package smoke; the other scripts provide no general help mode.

## 3. Environment and safety

Unit/mock tests use the standard library; the bootstrap helper and its tests need Python 3.11+ (`hashlib.file_digest`). The shared fixture needs no pip dependencies. The bootstrap integration additionally needs sysbench and matching `mydumper`/`myloader` from the pinned GitHub DEB v1.0.19-1; set `CDC_TEST_MYDUMPER_DIR` and `CDC_TEST_MYDUMPER_PACKAGE` as in the [runbook](dt-sysbench-bootstrap.md).

Server integration in its current form needs:

- Linux and running as root: the scripts use `mariadb-install-db --user=root`.
- `mariadb`, `mariadb-install-db`, source/target `mariadbd`, a matching pair `ha_duckdb.so`/`duckdb_cdc.so` built for the target SDK/server. DT is built independently from the checkout root; a direct engine build does not pull it in. The installed engine SDK must have exactly the same plugin version and `SERVER_VERSION` as DT and the MariaDB SDK.
- Installed MariaDB test TLS assets in `/usr/share/mariadb/mariadb-test/std_data`: `cacert.pem`, `untrusted-cacert.pem`, `server-cert.pem`, `server-key.pem`.
- For the GDB test, `/usr/bin/gdb` able to debug its own child process. If the environment forbids ptrace, that blocks the check and does not prove a correct shutdown; do not relax system restrictions automatically.
- For the benchmark, also sysbench with the MySQL driver and `/usr/share/sysbench/oltp_read_write.lua`, `mariadb-dump`; the parser assumptions were checked on sysbench 1.0.20.

The shared fixture uses TCP 24491/24492; `cdc_binlog_gate.py` uses the same ports. The benchmark uses source 24591, target 24592/24594; 24593/24595 in it are reader server IDs, not separate TCP listeners. **Runs that share ports must go one after another.**

Integration scripts create their own datadir/spool under `/tmp/cdc-plugin-*`; the binary log gate uses `/tmp/cdc-binlog-gate-*`; package smoke uses `/tmp/cdc-package-*`. They keep artifacts and stop their own processes. Nobody removes the kept datadirs: a full run of `cdc_staged_apply_integration.py` with 64 scenarios takes tens of gigabytes, and on a machine with `/tmp` on tmpfs it runs into ENOSPC. The sign is `bootstrap: 1 != 0` and `InnoDB: preallocating … failed with error 28` in `source-bootstrap.log`; the fix is to delete old `/tmp/cdc-plugin-*` between scenarios. Fault tests deliberately use SIGKILL/SIGSTOP and locks only on fixtures they created. Do not substitute a production datadir/spool and do not point them at the system MariaDB.

Source/target defaults are `/usr/sbin/mariadbd`. For the shared fixture, explicitly set matching binaries and the engine module if it is not installed in the standard plugin directory.

Standalone build with installed MariaDB SDK and engine SDK (Connector/C must be a PIC/OpenSSL static archive):

```bash
cmake -S . -B build \
  -Dduckdb-engine_DIR=/git/duckdb-engine/build/sdk/share/cmake/duckdb-engine \
  -DCMAKE_PREFIX_PATH=/usr -DDEB=1 -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DCMAKE_EXPORT_COMPILE_COMMANDS=ON \
  -DDUCKDB_CDC_CLIENT_ARCHIVE=<connector-c>/usr/lib/x86_64-linux-gnu/libmariadb.a \
  -DDUCKDB_CDC_CLIENT_INCLUDE_DIR=<connector-c>/usr/include/mariadb
cmake --build build -j 4
cmake --build build --target duckdb_cdc_spool_test duckdb_cdc_spool_group_test \
  duckdb_cdc_crc32_test duckdb_cdc_ddl_test duckdb_cdc_events_test \
  duckdb_cdc_filter_events_test duckdb_cdc_rewrite_test duckdb_cdc_table_filter_test duckdb_cdc_ddl_recovery_test \
  duckdb_cdc_metrics_test duckdb_cdc_plugin_api_test duckdb_cdc_server_build_test \
  cdc_api_probe cdc_api_legacy_engine cdc_api_bad_engine -j 4
for test in build/duckdb_cdc_*_test; do "$test" || exit "$?"; done
```

The SDK and Connector/C paths above are an example from the current environment; replace them with the paths of the installed SDKs. The result is `build/duckdb_cdc.so`. Neither installing on the host nor restarting MariaDB is needed for the build/unit tests. `DUCKDB_CDC_TEST_HOOKS` is OFF by default. Package metadata keeps the full release `2.0.1-3`, although the MariaDB CMake SDK gets the numeric `2.0.1`.

For clangd, link the generated command database to the checkout root:
`ln -s build/compile_commands.json compile_commands.json` (once, if the file
does not exist yet). This database covers both `cdc/` and the test-only API fixtures. Do not use the old
engine build database: the SDK paths and daemon target definitions differ.
After switching the database, restart the language server if it kept old diagnostics.

The GDB shutdown test needs debug information for DT's own code, including
the `sql` parameter in `myduck::cdc::Link::Sql`. A build without `CMAKE_BUILD_TYPE` gets
`-O2`, but not `-g`; debug sections from the static Connector/C do not replace this
information. For GDB use `RelWithDebInfo` or `Debug`, and if needed
point `CDC_TEST_CDC_PLUGIN` at a separate test build.

## 4. Running unit/mock tests

All commands below are run from the checkout root.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark_stats_test.py
python3 -B mysql-test/duckdb/cdc_benchmark_reuse_test.py
python3 -B mysql-test/duckdb/cdc_source_head_test.py
python3 -B mysql-test/duckdb/cdc_shutdown_order_gdb_test.py
python3 -B mysql-test/duckdb/cdc_bootstrap_test.py
python3 -B mysql-test/duckdb/cdc_package_smoke_test.py
```

The current set is 19 stats + 10 reuse + 8 source-head + 7 GDB-helper + 29 bootstrap + 8 package/SDK-mock checks/tests (the historical reuse baseline had 7). These are checks of parser/preflight/head logic, not a run of the DT applier. Do not replace running the source-head script with a single unittest discovery: its checks live in its own main.

## 5. Sequential functional/fault run

Example for installed MariaDB 13.2.2 and a module built strictly for its SDK:

```bash
export CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd
export CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd
export CDC_TEST_PLUGIN=/path/to/matching/ha_duckdb.so
export CDC_TEST_CDC_PLUGIN="$PWD/build/duckdb_cdc.so"

# Test-only root targets are EXCLUDE_FROM_ALL: the API test does not run without an explicit build
cmake --build build --target cdc_api_probe cdc_api_legacy_engine cdc_api_bad_engine -j 4
export CDC_TEST_API_PROBE="$PWD/build/cdc_api_probe.so"
export CDC_TEST_API_LEGACY_ENGINE="$PWD/build/cdc_api_legacy_engine.so"
export CDC_TEST_API_BAD_ENGINE="$PWD/build/cdc_api_bad_engine.so"

(
for test in \
  cdc_api_integration \
  cdc_plugin_integration \
  cdc_batch_ready_integration \
  cdc_table_filter_integration \
  cdc_table_filter_ddl_integration \
  cdc_ddl_recovery_integration \
  dt_rename_swap_integration \
  dt_savepoint_integration \
  dt_table_definition_integration \
  dt_source_events_integration \
  dt_skipped_ddl_integration \
  dt_passing_faults_integration \
  cdc_spool_group_integration \
  cdc_active_shutdown_integration \
  cdc_shutdown_order_gdb \
  cdc_fault_recovery_integration \
  dt_lock_wait_integration \
  dt_reader_stop_integration
do
  python3 -B "mysql-test/duckdb/${test}.py" || exit "$?"
done
)
```

The subshell stops at the first failed script and keeps the non-zero exit code without ending the interactive parent shell.

The staged suite is run separately with the same overrides; quick examples without test hooks:

```bash
python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py plans
python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py compact
```

Without an argument the staged script runs all registered scenarios, including checkpoint-holder/fault/online-compaction cases. Hook-based cases need an engine and a plugin built with `DUCKDB_CDC_TEST_HOOKS=ON`; normal production modules do not promise this. The bootstrap integration is not part of the common loop because it also needs pinned tools; its exact command is in the [snapshot runbook](dt-sysbench-bootstrap.md#10-repeat-the-isolated-tests).

By default the integration suites do not check the settings that ship. `cdc_plugin_integration.py` starts its target with `duckdb-cdc-apply-pipeline`, `-apply-accumulate` and `-native-decode` OFF; the shipped defaults (all three ON) are checked only with `DT_IT_APPLY_PATH=defaults`. The staged suite also turns these three settings off unless a scenario sets them itself. CI (`.github/workflows/build.yml`, `build.sh --run-tests`) runs only unit tests.

- `CDC_TEST_PLUGIN` is required if `ha_duckdb.so` is not found in the standard installed plugin directories (`/usr/lib/mysql/plugin`, `/usr/lib64/mysql/plugin`, multiarch MariaDB/MySQL or `/usr/local/mysql/lib/plugin`). The optional `CDC_TEST_CDC_PLUGIN` defaults to `build/duckdb_cdc.so` relative to the DT checkout. Overrides are useful for checking extracted package modules. The fixture creates its own `ROOT/plugins` with symlinks to both modules without changing the system plugin directory.
- The API test also takes `CDC_TEST_API_PROBE`, `CDC_TEST_API_LEGACY_ENGINE`, `CDC_TEST_API_BAD_ENGINE`; the defaults are `build/cdc_api_probe.so`, `build/cdc_api_legacy_engine.so`, `build/cdc_api_bad_engine.so` respectively, relative to the checkout. These are test-only modules, not contents of release packages.
- The `CDC_TEST_SOURCE_BINARY` and `CDC_TEST_TARGET_BINARY` defaults are `/usr/sbin/mariadbd`.
- `CDC_TEST_SOURCE_CASE_MODE` / `CDC_TEST_TARGET_CASE_MODE` set the startup `lower_case_table_names`. Usually do not set them by hand: the filtered suites create the needed isolated scenarios themselves.
- `cdc_binlog_gate.py` uses only `CDC_TEST_PLUGIN` (default `/usr/lib/mysql/plugin/ha_duckdb.so`) and `CDC_TEST_TARGET_BINARY`; package smoke and the CLI benchmark have their own CLI options. The benchmark requires an explicit `--plugin`.

The pre-separation baseline gave: legacy 72, batch-ready 36, filtered DML 237 with child fixtures, filtered DDL 341 with child fixtures, legacy DDL recovery 28, group spool 33, active shutdown 22, GDB 23, combined/source fault 83 — **875 assertions** in total. The number of assertions is the result of a specific run, not a version of the tests' public interface.

## 6. Package smoke

`cdc_package_smoke.py` explicitly runs both phases (`engine`, `cdc`) under the server policy `stable` and checks STABLE maturity of all engine/function/DT descriptors. The packaged `duckdb.cnf` sets no maturity override; the check does not depend on the server's implicit default policy. DT is loaded only in the second phase and stays runtime OFF.

The root `CMakeLists.txt` extracts the ABI for `duckdb-cdc-pair.txt` from `DUCKDB_PLUGIN_API_VERSION` of the installed SDK header `${DUCKDB_ENGINE_INCLUDE_DIR}/duckdb_plugin_api.h`. The header is part of the configure dependencies, so changing it regenerates the manifest. After an ABI change, the matching pair of modules must be rebuilt: old build/package artifacts do not become current because the documentation was fixed.

Historical package-pass counts refer to the versions named there. The fact that smoke/manifest were fixed does not mean a fresh package/server integration acceptance of the current ABI.

Pass the prefix of the **extracted package**, not the archive and not the installed system directory:

```bash
# Engine only
python3 -B mysql-test/duckdb/cdc_package_smoke.py /path/to/engine-prefix \
  --engine-only --server /usr/sbin/mariadbd

# Matching pair of separate packages
python3 -B mysql-test/duckdb/cdc_package_smoke.py /path/to/engine-prefix \
  --cdc-prefix /path/to/cdc-prefix --server /usr/sbin/mariadbd
```

Without `--engine-only` the smoke expects a separate `duckdb_cdc.so`; without `--cdc-prefix` it is searched for inside the engine prefix (for example, if both packages are extracted together). This is not a check of the old bundled module. The options `--install-db`, the repeatable `--install-db-arg`, `--client`, `--server` choose matching tools; there is no automatic fix of an ABI mismatch. The historical bundled baseline is 86 assertions, not the expected count of the split smoke. If nm/readelf are missing, the corresponding checks can be SKIPPED — such a run does not prove symbol/dependency isolation.

**Packaging safety:** the smoke packages nothing. Both current CMake entry points force `CPACK_SET_DESTDIR=ON` before including the SDK; the safe staging configuration is now fixed in the source. For previously generated CPack configs with absolute destinations, still use `-D CPACK_SET_DESTDIR=ON` explicitly or reconfigure the project. The historical incident with OFF in stage 0 does not describe the current default; do not repeat it against an old cache. Details: [stage 0 of the plan](dt-plugin-separation-plan.md#stage-0-reproducible-baseline).

## 7. Benchmark — separately and only on an explicit decision

```bash
out=$(mktemp -d /tmp/cdc-smoke.XXXXXX)
python3 -B mysql-test/duckdb/cdc_benchmark.py "$out" \
  --source-server /usr/sbin/mariadbd --target-server /usr/sbin/mariadbd \
  --plugin /path/to/matching/ha_duckdb.so --cdc-plugin "$PWD/build/duckdb_cdc.so" \
  --batched-only --table-filter \
  --rows 1000 --tables 2 --threads 4 --rate 100 --seconds 10
```

This is a small smoke example, **not a 2000-TPS capacity gate**. The output directory must already exist, be empty and have a path of no more than 75 bytes. Current guards: at most 1M total rows, 600 seconds, 64 threads and requested 2000 TPS; resources are also checked. These limits do not prove performance at the upper bound.

- `--batched-only` runs one target instead of a dual-target comparison.
- `--table-filter` uses `cdc_bench.*`; otherwise legacy database mode.
- `--batch-timeout-ms`, `--spool-group-timeout-ms`, `--spool-group-bytes` set the corresponding budgets/timers.
- `--reuse <previous-artifacts>` reuses the physical datadir/spool and **changes the fixture**. It needs the original `status=pass`, a clean shutdown, a matching profile/versions/module, hashes and a consistent state. Legacy bundled fixtures are explicitly rejected: moving to split needs a separate maintenance procedure with a full drain, not `--reuse` of an old performance fixture. This is not a universal restore and not a way to get around a failed summary. Do not run it against a kept reference without agreement; split validation does not require an automatic performance rerun.
- `--capture-only` / `--capture-no-fsync` are meant for separately instrumented experiments, not for normal durability checks. The flags by themselves do not turn the production plugin into such a mode.

The benchmark uses its own CLI options, not `CDC_TEST_*` variables. Run it explicitly; do not include it automatically in the functional loop.

## 8. Interpreting results and limitations

Check the process exit code, the JSON status, the assertions and the cleanup/server exits together. In some older entry points a cleanup error gives a non-zero exit code even if the JSON status set earlier stayed pass.

Integration usually uses `status=pass/fail`, package smoke uses `passed/failed`; the benchmark can also return `not_caught_up`. Child filtered scenarios have separate artifacts/summaries. The parent's combined JSON does not replace looking at child return codes and cleanup errors.

SIGKILL checks a process crash, not a power loss/kernel page cache loss. SIGSTOP is a hung source, not a real network partition. The Python suite does not replace the standalone C++ spool CRC/torn-tail/fsync-EIO tests, ASan/UBSan, MTR or the SDK/package matrix. Smoke and matching hashes do not mean production certification or maximum capacity.

Historical results and limitations of the latest baseline: [separation plan, stage 0](dt-plugin-separation-plan.md#stage-0-reproducible-baseline). Connecting a real target: [dt-target-setup.md](dt-target-setup.md).
