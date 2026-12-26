# History of the first implementation of batched DT as a MariaDB daemon plugin

## Status and goal

The first functional MVP was implemented in `cdc/` and registered as `DUCKDB_CDC` in `ha_duckdb.so`. **Later the plugin was moved into a separate `duckdb_cdc.so` and package (now version `2.0.1-3`).** The current architecture, build/package commands, C API/lifecycle and check results are in the [separation plan](dt-plugin-separation-plan.md); the current named load is in the [target setup](dt-target-setup.md). The sections below keep the MVP history: mentions of the bundled descriptor, earlier load commands and the deferred lifecycle split are not instructions for the new pair. This is not a claim of production readiness or of passing the full performance/SDK matrix.

Current state: engine/plugin package version `2.0.1-3` (`VERSIONS`), inter-module ABI 10 (`;duckdb-api=10`), STABLE descriptors and no maturity override in the packaged `duckdb.cnf`. A [manual mydumper/myloader snapshot](dt-mydumper-snapshot.md) and a [helper-based sysbench bootstrap](dt-sysbench-bootstrap.md) are available; initial load is not built into the daemon. Staged/pipeline/native apply and background/online compaction are described in the [speed changes overview](dt-apply-speed-changes.md). Current commands/tests are in [Python tests](dt-python-tests.md), not in the historical build snippets below.

### Implemented MVP scope before the library split

- At the bundled MVP stage the background daemon plugin was included in the default build (`DUCKDB_CDC=ON`, the build is turned off with an explicit OFF), but runtime enablement was still OFF; the reader and one applier run as separate threads inside `mariadbd`. The standard packaged `duckdb.cnf` keeps `plugin-maturity=gamma` and loads the engine and the existing functions by name, without auto-loading the experimental DT. To load DT, the operator explicitly sets `plugin-load-add=DUCKDB_CDC=ha_duckdb.so`. In the descriptor of that baseline the maturity was already gamma (change a4f837a4717), so relaxing the server policy to experimental is not needed; this does not establish production readiness. Shipping DT in the library does not mean the data transfer is enabled.
- Connector/C is linked as a private PIC static archive with locally hidden symbols. `dlmopen` is not used: it turned out to be unsafe when threads are re-created with a separate libc.
- The reader requires TLS with certificate verification, `mysql_native_password`, ROW/FULL/CRC32. Reading resumes by file/position, and MariaDB GTID is used to recognize source transaction boundaries. Automatic GTID switching of the source is not implemented.
- A segmented spool with CRC32, group fsync, an exclusive lock, identity check, recovery of an unfinished tail and deletion of old segments that are fully applied. `Run`/`flush_group` in `cdc/plugin.cc` accumulate only completed source transactions; `Spool::AppendBatch` in `cdc/spool.cc` publishes index/sequence after syncing all touched segments. The reader reconnect cursor can be ahead of durable received only within the live RAM buffer, and this lead is not stored as a checkpoint.
- Batches of whole source transactions are applied through the local SQL service and `BINLOG` inside one SQL transaction. The data and the checkpoint in `_duckdb_cdc.checkpoints` are committed together.
- Limited CREATE/DROP/RENAME/TRUNCATE and ADD/DROP COLUMN, forced `ENGINE=DuckDB`, a durable journal and a stop on unsupported DDL. `Applier::Impl::Ddl/Recover` in `cdc/applier.cc` write snapshots of both catalogs before DDL and a completion marker after a successful check. If the original state matches, the operation is repeated; completed DROP/RENAME are recognized without a repeat, TRUNCATE allows a safe repeat, and a confirmed marker lets the checkpoint be finished without repeating CREATE/ALTER.
- OFF/ON, restart, rotation and DT unload manage the threads cooperatively. The early engine callback `quack_pre_shutdown` in `ha_duckdb_quack.cc` first keeps the Quack stop, then calls `cdc::Shutdown` from `cdc/plugin.cc` and joins DT before the plugin/table infrastructure is torn down. Late engine/daemon deinit also call the idempotent stop as a fallback.

### Limits of the first MVP

- The bootstrap must provide a matching schema and data in the configured database in advance, together with the starting file/position. Independent local writes and DDL are forbidden by the operating contract, but not blocked by a separate engine-level mechanism; analytical users need only read privileges.
- One source and one ordered applier. The legacy `database` mode is still limited to one database and blocks transactions outside it. The `include_tables` mode selects tables of several databases for DML and supported whitelisted DDL. Unknown/ambiguous DDL stops the stream even on a table that is presumably excluded.
- The maximum source transaction is limited to 64 MiB. The planned streaming processing of larger transactions does not exist yet. The initial spool limit is 1 GiB; the minimum configurable one is 256 MiB.
- Old `_duckdb_cdc.ddl_intents` records without snapshots need manual reconciliation. The new `_duckdb_cdc.ddl_recovery` stores the original/final snapshots and the completion marker. If the catalogs diverge, recovery stops. For CREATE/ALTER there is still an ambiguous window after the SQL runs but before the durable marker: a changed schema without a marker cannot be confirmed automatically until the expected post-DDL schema fingerprint is implemented. This case is checked by a SIGKILL test and stays fail-closed. The snapshots include MySQL SHOW CREATE and DuckDB names/types/nullability/defaults; this is detection of changes relative to its own snapshots, not proof of full cross-engine type equivalence.
- The DDL parser is deliberately limited to ASCII and does not allow DEFAULT expressions, UNIQUE, generated columns, partitioning or arbitrary ALTER. DDL with TIMESTAMP is rejected until the source time context and implicit timestamp defaults are implemented. This is a DDL limitation, not a general ban on row events for temporal columns created in advance.
- Not implemented: XA, MINIMAL/FULL_NODUP, compressed/encrypted event formats, automatic failover and resnapshot. Source file positions are limited to 32 bits by the current Connector/C dump API.
- The `received`/`applied` counters mean sequences of spool records, including service rotate boundaries; `spool_bytes` is the physically retained bytes, including the applied tail of the active segment. The new `pending_records`/`pending_bytes` count the exact known unapplied queue and payload bytes (including FDE/rotate), not the number of user transactions. `received_file/position` and `applied_file/position` publish source coordinates. `pending_age_seconds` is the age of the oldest known queue event, and `apply_lag_seconds` becomes UNKNOWN when there is no open source connection. These are local spool snapshots, not a guarantee that the upstream head has been reached. `metrics_ready=0` means initialization is not finished; timestamp=0 means unknown time. Headers have one-second resolution; negative clock-skew intervals are clamped to zero.
- `last_apply_us`/`apply_us`/`apply_calls` include completed Apply attempts, including failed ones; `apply_stage` shows the current stage. `last_injection_us` measures the injection phase (in synchronous mode, BINLOG encoding/application), `last_checkpoint_us` the write of the checkpoint position (DELETE and INSERT) together with the stage merge that the engine runs inside this DELETE, `last_commit_us` the explicit COMMITs. `last_ddl_us` covers the whole DDL operation and overlaps with checkpoint/commit durations. Since API 10 the engine measures the duration of the DeltaAppender flush and the stage merge (`Duckdb_cdc_flush_only_us`, `Duckdb_cdc_merge_us`). SHOW variables are read one by one, there is no atomic snapshot; `Duckdb_cdc_status_epoch` is moved only by publications of flushes, timings and the spool, so an equal epoch before and after reading only means that no such publications happened between the reads. Details are in the two "SHOW STATUS counters" sections below.
- Connect/read/write timeouts give no strict upper bound for the time of DNS resolution or completion of a DuckDB commit.
- The full DT performance gate on 8 × 10 million rows has not been run yet; results of the built-in MariaDB applier are not a measurement of this DT.

### SHOW STATUS counters: flushes and injection

The public flush counters describe completed units of work, not submitted ones. The committer runs COMMIT and stage release asynchronously, so submitting a flush says nothing about its outcome; the counters are increased at the moment the outcome is known (`Applier::Impl::Collect`), exactly once per flush, both on the normal path and for the last flush at stop.

| Counter | What it means |
|---|---|
| `Duckdb_cdc_flushes` | Flushes with a successful COMMIT and a released stage. Only this number is valid for the ratio of flushes to the window time. |
| `Duckdb_cdc_flushed_batches` | Input batches that went into successfully committed flushes; `flushed_batches / flushes` is the average number of input batches per flush. |
| `Duckdb_cdc_max_flush_batches` | The largest number of input batches in one successful flush; accumulate shows up as growth of this value. |
| `Duckdb_cdc_flushes_submitted` | Flushes handed to the committer: successful, failed and those still in progress. When idle, `flushes_submitted = flushes + flush_failures`; more means a flush has not finished yet. |
| `Duckdb_cdc_flush_failures` | Failed flushes: the position write or COMMIT ended with an error. The position of such a flush does not move; the stage is cleared, the records stay in the spool and are replayed on the next start. A stage clear that fails after a successful COMMIT is not a failed flush: the flush, the applied position and the counters are published as committed, then the worker stops in `ERROR` with the cleanup error and the next start clears the stage. |
| `Duckdb_cdc_flush_batches_submitted` | Input batches that went into submitted flushes, successful and failed. |

The injection phase is measured by workers, not by the moment of entering the wait:

* `Duckdb_cdc_injection_us` is the wall time of the phase: from submitting the slices to the end of the last worker. In synchronous mode (one worker without pipeline) there are no workers or flushes, and the counter, as before, adds up the durations of BINLOG statements.
* `Duckdb_cdc_injection_wait_us` is the part of the same time that the main thread spent waiting for workers. It is nested in `injection_us` and is not added to it: the difference `injection_us - injection_wait_us` is worker time overlapped with decoding the next batch.
* `Duckdb_cdc_injection_cpu_us` is the total CPU time of the phase's workers (`CLOCK_THREAD_CPUTIME_ID` inside the worker thread). It can be less than their duration: a worker waits for the local SQL service.
* `Duckdb_cdc_injection_workers_us` is the sum of worker durations; slices run in parallel, so the sum can exceed the phase, but it is never less than the slowest worker.
* `Duckdb_cdc_injection_slices` is the number of slices run by workers; in a phase with few records it is less than `duckdb_cdc_inject_workers`.

| Last-phase counter | What it means |
|---|---|
| `Duckdb_cdc_last_injection_us` | Wall time of the last published injection phase. |
| `Duckdb_cdc_last_injection_wait_us` | Main thread wait in the same phase; published together with `last_injection_us`, including as zero if the thread did not block. Never more than `last_injection_us`. |
| `Duckdb_cdc_last_injection_cpu_us` | CPU time of the workers of the last phase. |
| `Duckdb_cdc_last_injection_workers_us` | Sum of worker durations of the last phase. |
| `Duckdb_cdc_last_injection_slowest_worker_us` | The slowest worker of the last phase: together with `last_injection_slices` it shows uneven slices. |
| `Duckdb_cdc_last_injection_slices` | Number of slices of the last phase. |

A flush submitted to the committer is counted even when the next batch ended with an error: before rethrowing the error, the applier collects its outcome. A lock wait (`LOCK_WAIT`, section 6.2 of the [target setup](dt-target-setup.md)) rolls back the flush and can also increase `flush_failures`, `commit_failures` and `apply_calls`.

A stop (`OFF`, plugin unload, SIGTERM) does not lose work already submitted: before the last publication the applier runs `Quiesce()`, which waits for the current injection and the committer, including COMMIT and stage clear, but does not start new flushes. So `applied` and the time metrics at the moment of `STOPPED` describe all committed work, and records that did not reach a committed flush stay in the spool and are replayed on the next start (the stage is cleared). If the last COMMIT ended with an error, the position does not move, the error is published in `error` and `flush_failures` increases, but the stop does not turn into a thread crash.

In a build with `-DDUCKDB_CDC_TEST_HOOKS=ON` the COMMIT error path can be checked with markers (there is no scenario with them in the test set yet): `DUCKDB_DT_TEST_COMMIT_FAIL` is the path to a file; if it exists, the committer's next COMMIT fails (the file is deleted); `DUCKDB_DT_TEST_COMMIT_SLEEP_US` makes COMMIT longer so that a flush is guaranteed to be in progress during the stop. A normal build has no such variables, and the environment is not read on the COMMIT path.


### SHOW STATUS counters: stage time, volume and consistency

The plugin does not see part of the commit path: the COMMIT it issues goes inside the engine through
`DuckdbContext::flush_appenders()` (`runtime/duckdb_context.h`), which does two different things -
`DeltaAppenders::flush_all()` and `CdcStage::Merge()`. Both calls live in `ha_duckdb.so`, so
time and rows are counted where the calls are made and handed to the plugin as one block through
`stage_report()` - the last field of `duckdb_engine_api_v1` (API version 10). The plugin reads the block
with one call under the same mutex under which it publishes the status, and exposes the fields as its own
counters. An engine without this field (NULL pointer) loads and works, but stage counters are not
published; a plugin built against API version 9 does not connect to a version 10 engine at all,
so the pair of libraries always describes the same set of fields.

Nesting is the only thing that allows subtracting these numbers from each other:

    [injection]         workers write the stage; on the fallback path, flush_all of their stage tables
                        -> Duckdb_cdc_flush_only_us  (sum over workers)
    [checkpoint section] CompactPosition, BEGIN, RequestMerge, DELETE position, INSERT position
                        -> Duckdb_cdc_flush_us       (contains the merge below)
          inside DELETE, before its query:
             Merge      -> Duckdb_cdc_merge_us
    [COMMIT]            flush_all of the position row, WAL, fsync
                        -> Duckdb_cdc_commit_us
    [Clear]             release of stage segments after COMMIT
                        -> Duckdb_cdc_clear_us       (outside COMMIT)

The engine runs the merge in the first statement of this thread after `RequestMerge` that reads or
deletes rows of a DuckDB table; for the committer that is the DELETE of the position row. So `merge_us` is nested in
`flush_us` (the checkpoint section), and `commit_us` is the flush of one position row and the DuckDB commit itself.
If another such statement appears before the DELETE, or the position write changes order, the merge and its
time move together with it. `flush_only_us` belongs to the injection phase: it is a sum over workers,
it can exceed the elapsed injection time and has nothing to do with COMMIT. `clear_us` comes after
a successful COMMIT and is not part of `commit_us`. Allowed formulas: merge share of the window -
`d_merge_us / 1e6 / window_s`; average checkpoint time without merge -
`(d_flush_us - d_merge_us) / d_flushes`; average COMMIT - `d_commit_us / d_flushes` (divide by
successful flushes, not by Apply calls). The stage timers move only in staged modes
(`duckdb_cdc_inject_workers > 1` or `apply_pipeline`), `flush_only_us` only on the stage fallback
path; on the synchronous path there is no stage, and they stay zero - this is a property of the path, not
a missing measurement. A merge failure shows up as a position write error, not in
`commit_failures`.

| Counter | Unit | What it means | Invariant |
|---|---|---|---|
| `Duckdb_cdc_merge_us` | µs, cumulative | time of `CdcStage::Merge()` over all connections | monotonic; nested in `Duckdb_cdc_flush_us` (checkpoint section) |
| `Duckdb_cdc_last_merge_us` | µs | the same merge of the last call | gauge |
| `Duckdb_cdc_flush_only_us` | µs, cumulative | time of `DeltaAppenders::flush_all()` on the stage workers, sum | monotonic; part of the injection phase |
| `Duckdb_cdc_last_flush_only_us` | µs | the last flush_all | gauge |
| `Duckdb_cdc_clear_us` | µs, cumulative | stage release after COMMIT (`EngineStage::Clear`) | monotonic; outside `commit_us` |
| `Duckdb_cdc_last_clear_us` | µs | the last Clear | gauge |
| `Duckdb_cdc_commit_calls` | count, cumulative | COMMITs that returned success | monotonic; `flushes <= commit_calls` |
| `Duckdb_cdc_commit_failures` | count, cumulative | COMMITs that threw an exception | monotonic; not included in `commit_calls` |

Volume is counters, not gauges: these are sums over the whole process lifetime.

| Counter | Unit | What it means | Invariant |
|---|---|---|---|
| `Duckdb_cdc_src_transactions` | spool records, cumulative | transactions read from the source; the service rotate record is included, as in `received` | monotonic |
| `Duckdb_cdc_row_events` | row images, cumulative | row images in the binary log: UPDATE FULL = 2, INSERT and DELETE = 1 | `>= Duckdb_cdc_row_changes` |
| `Duckdb_cdc_row_events_unknown` | row events, cumulative | events whose geometry the decoder could not walk (unknown column type, truncated image, extra bytes) | outside `row_events` and `row_changes` |
| `Duckdb_cdc_row_changes` | changes, cumulative | logical changes: UPDATE of one row = 1 | `<= row_events` |
| `Duckdb_cdc_stage_rows` | rows, cumulative | stage rows absorbed by successful merges, both paths (native inject and staged BINLOG) | `>= Duckdb_cdc_flush_keys_total` |
| `Duckdb_cdc_rows_deleted` | rows, cumulative | deleted by merge from the target tables, from the DELETE result | monotonic |
| `Duckdb_cdc_rows_inserted` | rows, cumulative | inserted by merge into the target tables | monotonic |
| `Duckdb_cdc_rows_deleted_unknown` | statements, cumulative | DELETEs whose result brought no row count | outside `rows_deleted` |
| `Duckdb_cdc_payload_bytes` | bytes, cumulative | payload of spool records | `<= framed_bytes` |
| `Duckdb_cdc_framed_bytes` | bytes, cumulative | 48 + file name + payload: what the spool writes to disk | `>= payload_bytes` |
| `Duckdb_cdc_staged_statement_bytes` | bytes, cumulative | statements handed to the engine (BINLOG chunks), not payload | monotonic |

Keys and batch folding:

| Counter | Unit | What it means | Invariant |
|---|---|---|---|
| `Duckdb_cdc_flush_keys` | keys | unique keys of the last measured flush (size of the winner selection) | gauge; `<= Duckdb_cdc_flush_stage_rows` of the same flush |
| `Duckdb_cdc_flush_keys_total` | keys, cumulative | sum of unique keys over measured flushes | `<= Duckdb_cdc_stage_rows`; average - `/ Duckdb_cdc_flushes` |
| `Duckdb_cdc_flush_stage_rows` | rows | stage rows absorbed by the last merge | gauge; divisor for folding |

Consistency:

| Counter | Unit | What it means | Invariant |
|---|---|---|---|
| `Duckdb_cdc_status_epoch` | count, cumulative | publication epoch of the status block: grows with every completed publication under the same mutex | strictly increasing; equal values before and after reading do not guarantee a whole block |
| `Duckdb_cdc_backlog_records` | spool records | `received - applied`, recomputed where both move, under the same mutex | gauge; `>= 0`; `0` when fully applied |

Where it is counted:

* `cdc/events.cc` - `row_events`, `row_changes`, `row_events_unknown`. The applier's
  decoder counts rows in the same pass (`RowShapeCache`); `DecodeEffects` without a cache
  falls back to a separate `CountRows` pass. The value width is taken from the column
  type, so an event whose geometry could not be walked goes into `unknown`, not into the
  sum.
* `cdc/plugin.cc` (`append`, `publish_timings`, `publish_applied`, `State`) -
  `src_transactions`, `payload_bytes`, `framed_bytes`, `status_epoch`, `backlog_records` and
  publication of the whole block.
* `cdc/applier.cc` (`Apply`, `ApplyStaged`, `Launch`, `Commit`) - `staged_statement_bytes`,
  `clear_us`, `commit_calls`, `commit_failures`.
* `runtime/duckdb_context.h` (`flush_appenders`) - `flush_only_us`, `merge_us` and their `last_*`.
* `runtime/delta_appender.cc` (`MergeStage`) - `stage_rows`, `rows_deleted`, `rows_inserted`,
  `flush_keys`, `flush_keys_total`, `flush_stage_rows`. Stage rows accumulate on write
  (`NativeBatch::Inject` in `runtime/dt_native_stage.cc`, `Register`, `PrepareRows`, `ApplyRows`),
  and get into the cumulative counters only after a successful merge. Rows are counted
  the same way on both paths, keys only where winners are selected in memory: the merge of
  materialized stage tables selects them in SQL and gives no key counter, so such tables
  add 0 to `flush_keys`/`flush_keys_total`.

Limitations to read together with the numbers. The engine adds `stage_rows`, `rows_*` and `flush_keys_total`
only after a successful merge: a failed merge and its repeat are counted once.
A merge whose transaction then did not commit is still counted. Timers also count failed
attempts. `flush_only_us` counts only the flush on the DT stage workers.
`row_events`, `row_changes` and `row_events_unknown` count only applied rows: a repeat
after `LOCK_WAIT` does not increase them. Events of tables excluded by the table filter are not in them, but they are in
payload/framed bytes: those are counted before filtering. `row_events_unknown` grows on a column
type the walker does not know, and on old-format time columns (binary log types 7, 11,
12; they are written, for example, by a source with `mysql56_temporal_format=OFF`); the changes of such an event are not
measured, and the number of images must not be substituted for them.

Cost of instrumentation: the clock is read twice around a call per batch (`flush_all`, `Merge`,
Clear), not per row; per stage row in native inject there is one addition, in staged fallback one
atomic increment.

### Table filtering: DML, DDL and recovery, stages 1–3

The `TableSelection` matcher and the `TableKey` type from `cdc/table_filter.h`/`cdc/table_filter.cc` are connected to production: `Run` in `cdc/plugin.cc` creates the selection, `ReadMap` in `cdc/events.cc` calls the matcher, and `Applier::Impl::Apply` in `cdc/applier.cc` validates the selected qualified table names. The startup setting `duckdb-cdc-include-tables` sets the allowlist and is mutually exclusive with `duckdb-cdc-database`. Without the new setting the legacy mode is kept; an explicit empty/whitespace-only allowlist is an error, not permission to copy everything.

Rules of the first stage: `database.table` and `database.*`, CSV with spaces only around items. Rule components are unquoted ASCII `[A-Za-z0-9_$]` of 1..64 bytes; the list size is up to 64 KiB. Empty items, partial wildcards, `%`, ambiguous separators and system databases are rejected; `_` is an ordinary character, not an SQL LIKE wildcard. Order, duplicates and exact rules under `database.*` are normalized into a stable string with a format version and the source `lower_case_table_names`. The SHA256 of the canonical string is included in the versioned filtered binding of the checkpoint/spool. In a filtered checkpoint the legacy column `source_database` is empty: the binding defines the scope. Old single-database identities are not reinterpreted; there is no automatic migration.

With mode=0 the comparison is bytewise, with mode=1/2 ASCII case is folded. Full Unicode case folding is not implemented: if it is needed for a comparison, the matcher returns an error instead of a silent mismatch. A wildcard does not need table name folding and can select a raw name from metadata, including one with Unicode/punctuation; decoder/applier support for such a table is checked separately. Empty/NUL-containing metadata names are rejected.

Filtering runs after the durable spool: source events, including those of excluded tables, stay in the spool. This does not reduce the network stream and is not a security boundary. `DecodeSelected` in `cdc/events.cc` tracks table_id within the boundaries of the source statement, keeps the order of selected events, moves STMT_END to the last selected row and recomputes its CRC32. The shared CRC32 helper was moved from the spool to `cdc/crc32.h` without changing the algorithm. FDE, checksums, TABLE_MAP/row header boundaries and bitmaps are checked; there is no full decoding of values of excluded rows. Row post-header lengths are checked for the type actually encountered, not for unused FDE slots: source 13.2.2 declares length 30 for DELETE_ROWS v2 while generating ordinary v1 events.

The selected projection of a mixed transaction is applied atomically with the checkpoint; a fully excluded transaction advances only the service checkpoint. Unfinished filtered payloads are not allowed into apply, except source FDE-only rotation markers. Selected rows require full column bitmaps, including protection from session-level MINIMAL under global FULL. Runtime filtered apply requires CRC32. An upstream INCIDENT stops the filtered reader instead of a silent skip.

The case mode is taken from the actual target `lower_case_table_names` and is part of the binding. The reader checks that the source mode is equal on every connection before opening the dump; on filtered startup both spool apply and pending DDL journal recovery wait for the first successful check. `Run` in `cdc/plugin.cc` calls the deferred `Applier::Recover` from `cdc/applier.cc` before the first Apply; `metrics_ready` stays 0 and `apply_stage` stays RECOVERING until recovery finishes. So starting a filtered replay needs a reachable source. Legacy recovery in Init/offline replay was not changed. Reordering/duplicates/wildcard absorption keep the binding; a change of the selected set or of the case mode is an error. Enlarging the allowlist needs a consistent bootstrap; a mismatch must not be worked around by clearing the checkpoint/spool or by a new stream without a bootstrap.

The DDL stage uses the full existing whitelist, not a prefix/regex classifier. `DecodeSelected` in `cdc/events.cc` accepts a separate standalone DDL GTID with QUERY; mixed row/DDL, XA and statement-based DML are forbidden. `PlanFilteredDdl` from `cdc/ddl.cc` is called in `Applier::Impl::Ddl/Recover` (`cdc/applier.cc`): it first parses the whole SQL, then resolves database.table by an explicit qualifier or the QueryEvent database. Another default database does not exclude an explicitly selected table. Supported: CREATE TABLE, DROP TABLE, TRUNCATE, RENAME of one or several tables and ALTER ADD/DROP COLUMN within the limited grammar. CREATE SELECT/LIKE, MODIFY, database-wide DDL, DROP of several tables, FK/UNIQUE/generated and DEFAULT expressions other than supported literals and unknown syntax are not skipped even for excluded objects.

Before DDL the preceding DML prefix is applied and checkpointed. For selected DDL the qualified canonical SQL and catalog snapshots are saved in the existing journal; for DDL proven excluded, only a checkpoint, without target DDL/catalog validation/journal. RENAME across the selection boundary is forbidden in both directions; for a chain only the first and the last name count. A RENAME of several tables runs as one statement together with `_duckdb_cdc.rename_pending TO rename_finished`: DuckDB commits all renames of a statement together, so after a crash the name of this table shows whether the swap ran even when the tables have the same structure. Two selected names are allowed only within one schema: the existing engine converter does not support cross-schema rename; two excluded names may be in different schemas. The selected cache validation is cleared after a successfully completed DDL.

DDL snapshots in `Applier::Impl::Snapshot` (`cdc/applier.cc`) are addressed by explicit database/table, not the empty legacy database. In case-insensitive filtered mode the metadata lookup resolves the actual name from MariaDB and checks the corresponding DuckDB catalog. Recovery classifies the canonical journal SQL again with the same filter binding and requires selected=true; a filter change is still blocked until recovery. The existing fail-closed for CREATE/ALTER after the SQL but without a durable completion marker is not relaxed. CREATE IF NOT EXISTS does not repair a schema that diverged earlier and does not prove source schema equivalence; a consistent bootstrap, a supported schema with PK and no independent target writes/DDL remain MVP conditions. Selected databases are not created automatically.

There are no new selected/filtered metrics counters yet; the existing applied/lag mean the processed source cursor, including filtered transactions and excluded DDL, not the number of written rows.

Results of the earlier DML stage 2: matcher 99 checks pass on GCC and Clang ASan/UBSan. Added `duckdb_cdc_filter_events_test` and `mysql-test/duckdb/cdc_table_filter_integration.py`. The latter creates an isolated source/target and checks mixed cross-database DML, excluded missing targets, an empty projection, STMT_END, rollback on a wrong target column type and replay after the fix, restart/rotation, a durable backlog on a filter change, and SIGKILL during apply with a locked checkpoint. Separate fixtures check case mismatch, selected/excluded DDL barriers and session-level MINIMAL. On installed MariaDB 13.2.2 the full DML run of stage 2 is 237 checks pass: main scenario 132, case mismatch 24, consistent mode=1 with mixed-case rules and canonical restart 31, selected DDL barrier 26, session MINIMAL 24. Legacy integration 72 pass, group spool 33 pass, DDL recovery 28 pass. Filtered/legacy event unit suites passed Clang ASan/UBSan; spool/group/metrics units pass after the CRC move. MTR space_reclaim with --check-testcases also passes. This is the historical DML/recovery gate before the DDL extension; it is not a full MTR/remote CI or performance gate.

```bash
cmake --build build --target duckdb_cdc_table_filter_test duckdb_cdc_filter_events_test -j 3
./build/duckdb_cdc_table_filter_test
./build/duckdb_cdc_filter_events_test
CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd \
  python3 -B mysql-test/duckdb/cdc_table_filter_integration.py
```

Check of DDL stage 3 on installed MariaDB 13.2.2: `mysql-test/duckdb/cdc_table_filter_ddl_integration.py` passed 341 checks. Main scenario 89, rename-out 26, rename-in 26, selected cross-schema 31, unsupported excluded MODIFY 26, DML-prefix barrier 27, ambiguous ALTER 47, folded catalog/restart 35, pending journal with an unconfirmed source 34. The last scenario keeps a prepared TRUNCATE, restarts only the owned target and substitutes a fresh isolated source with a different case mode; journal/data/checkpoint stay unchanged.

After the DDL extension the DML suite passed 237 checks again, legacy 72, legacy DDL recovery 28, group spool 33. The DDL parser and filtered event units pass GCC and Clang ASan/UBSan. MTR space_reclaim with --check-testcases pass. This is a local functional/recovery gate, not a full MTR/remote CI, not a cross-version runtime matrix and not a performance/release gate.

The legacy regression found a flaky test fence: after the last XID the source can asynchronously append a BINLOG_CHECKPOINT, which the production reader skips. Rows and spool were fully applied, but the comparison with the physical EOF gave a timeout. The test `source_head()` in `cdc_plugin_integration.py` now removes only a contiguous tail of recognized FORMAT_DESC/GTID_LIST/BINLOG_CHECKPOINT and does not step back before bootstrap P0. On XID, QUERY or an unknown type the trimming stops. Exact row/checkpoint equality is kept, the production reader is not changed. A separate `cdc_source_head_test.py` passes 8 checks, including this case, an unknown tail and the bootstrap floor.

```bash
cmake --build build --target duckdb_cdc_ddl_test duckdb_cdc_filter_events_test -j 3
./build/duckdb_cdc_ddl_test
./build/duckdb_cdc_filter_events_test
python3 -B mysql-test/duckdb/cdc_source_head_test.py
CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd \
  python3 -B mysql-test/duckdb/cdc_table_filter_ddl_integration.py
```

Example of the new mode (instead of `duckdb-cdc-database`, with DT already loaded and the other connection/bootstrap settings in place):

```ini
[mariadbd]
duckdb-cdc-include-tables=app.orders,app.customers,crm.*
duckdb-cdc-enabled=OFF
```

Before enabling you need a consistent snapshot of the selected tables, identical source/target names and compatible schemas with PK. Source DDL must stay within the supported subset; an unknown operation blocks the stream even for an excluded table. The allowlist of a running stream cannot be changed.

### Build and check

You need a MariaDB plugin SDK matching the server, Connector/C headers and an OpenSSL-built `libmariadb.a` (or `libmariadbclient.a`) suitable for shared linkage, plus OpenSSL and ZLIB development files. The API/link check at configure rejects an incompatible client archive, including a GnuTLS archive with the current OpenSSL link configuration. The client archive symbols must stay hidden in the final `ha_duckdb.so`; a dynamic dependency on `libmariadb.so` is not needed. The package path `build.sh -p` explicitly enables DT even with an old cache OFF; direct CMake uses the default ON only for a new/non-overridden option.

```bash
cmake -S . -B build -DDUCKDB_CDC=ON
cmake --build build --target duckdb duckdb_cdc_spool_test duckdb_cdc_spool_group_test duckdb_cdc_ddl_test duckdb_cdc_events_test duckdb_cdc_ddl_recovery_test duckdb_cdc_metrics_test -j 5
./build/duckdb_cdc_spool_test
./build/duckdb_cdc_spool_group_test
./build/duckdb_cdc_ddl_test
./build/duckdb_cdc_events_test
./build/duckdb_cdc_ddl_recovery_test
./build/duckdb_cdc_metrics_test
python3 -B mysql-test/duckdb/cdc_binlog_gate.py
python3 -B mysql-test/duckdb/cdc_plugin_integration.py
python3 -B mysql-test/duckdb/cdc_ddl_recovery_integration.py
python3 -B mysql-test/duckdb/cdc_spool_group_integration.py
python3 -B mysql-test/duckdb/cdc_active_shutdown_integration.py
python3 -B mysql-test/duckdb/cdc_shutdown_order_gdb.py
```

The integration scripts use separate datadirs in `/tmp`, keep artifacts and stop only the servers they created. Their current source/target binary paths and ports are set in the scripts themselves.

Checked local setup: source 11.4.14, target and SDK 11.4.15. The BINLOG gate passed 17 checks of atomicity, rollback and rejection of partial after-images, including FULL → MINIMAL/FULL_NODUP inside one package. The end-to-end daemon test passed 72 checks (including the new metrics assertions): merging 100 source transactions, packet chunking with `max_allowed_packet=16 KiB`, OFF/ON, rotate, SIGKILL/restart, unavailable/restarted source, startup enablement, TLS rejection, DDL and keeping the backlog/intent. The three original standalone unit executables passed the normal build and ASan/UBSan; recovery/metrics unit targets were added and checked. A separate DDL recovery integration passed 28 checks with four SIGKILLs: prepared TRUNCATE, marked ALTER, unmarked RENAME and a safe stop on unmarked ALTER. Earlier nine native/security MTR runs were selected and passed. This is not the full MTR suite and not original-scale performance coverage.

A normal build with `-DDUCKDB_CDC=OFF` is checked separately by the BINLOG gate under the unchanged gamma policy: `DUCKDB_TEST_MATURITY=gamma python3 -B mysql-test/duckdb/cdc_binlog_gate.py`.

### DT delivery in packages of the repl branch

The DT build is enabled by default also for the direct CMake package path in CI. `build.sh -p deb|rpm|tgz` additionally passes an explicit ON so that an old cache OFF does not exclude DT from the package. The workflow `.github/workflows/build-foundry.yml` includes pushes to the `repl` branch; ZLIB development packages were added to the build prerequisites. Connector/C headers are searched for in mariadb/mysql layouts, and hiding client symbols uses the basename of the chosen static archive. With a standalone layout, CMake sets `etc/my.cnf.d` only if the SDK did not define INSTALL_SYSCONF2DIR, so that TGZ also contains the config.

Delivery stays in the existing `ha_duckdb.so`/engine package, without a separate DT `.so` and without changes to the shutdown lifecycle. The standard config contains gamma and a by-name load of the engine + 14 existing functions. The experimental daemon is not loaded automatically. For it the operator separately allows experimental and adds a named load; after loading, the runtime is still OFF until a consistent bootstrap and an explicit enable.

New check: `python3 -B mysql-test/duckdb/cdc_package_smoke.py <extracted-package-root>`. It uses the actual packaged `.so` and `duckdb.cnf`, creates a separate datadir, checks gamma startup without DT, named experimental DT startup with runtime OFF, persistence of a row after restart, private client exports and exit=0. `--server`, `--install-db` and the repeatable `--install-db-arg` allow using a separate compatible installation. A wrong archive is checked separately by a negative configure test: refusal instead of silently turning DT off.

Local checks were done on SDK/server 11.4.15: DEB and standalone TGZ were built, smoke of 86 checks pass. Before the build was enabled, this test detected the absence of DUCKDB_CDC; the initial TGZ also detected the absence of the config, which was fixed by the fallback. DT integration: 72 pass, deterministic shutdown regression pass. In addition, a real `build.sh -p deb` successfully rebuilt the package from a cache with CDC=OFF set in advance; smoke of its extracted payload also 86 pass. Full MTR/RPM and remote GitHub CI are not confirmed by this. The SDK 13.2.2 installed in the environment revealed an existing incompatibility of this branch with ha_table_exists in `duckdb_udf_wrappers.cc`, already with CDC=OFF; it was not fixed in this step. The system MariaDB/datadir was not changed.

### DT workload smoke and the open performance gate

`mysql-test/duckdb/cdc_benchmark.py` supports `--batch-timeout-ms` and `--batched-only`. By default it compares two real DT targets on one quiescent snapshot: per-TX (`batch_bytes=1024`, singleton confirmed by metrics) and batched. sysbench preparation runs without binary logging; the snapshot and the final ordered-row SHA256 are streamed rather than collected whole in RAM. During the load the source head and DT metrics are saved, after it a bounded drain runs. The watchdog requires at least 10 GiB of free disk and 2 GiB MemAvailable. All datadirs/logs are kept. The native barrier arm is absent on the current unpatched server.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark.py "$(mktemp -d /tmp/cdc-bench.XXXXXX)"
```

First smoke: 2 × 1 000 rows, 4 clients, requested 100 TPS, 10 seconds. Got 1 011 transactions / 100.99 TPS, 0 reads and 4 writes per transaction. Per-TX made 1 011 batches, batched made 79; both caught up with the source, the full ordered-row hashes matched.

Extended smoke: 8 × 10 000 rows, 16 clients, requested 400 TPS, 30 seconds, drain up to 60 seconds. Got 12 082 transactions / 402.57 TPS. Batched applied all 12 082 in 382 batches and passed the full hash comparison; per-TX applied 2 475 and did not catch up with the source. During the active load the approximate applied source timestamp age of batched grew from about 1.2 to 13.2 seconds. **This run does not confirm a sustained 400 TPS**, even with successful catch-up after the load. This is 80 thousand, not 80 million rows; both targets share the disk/CPU resources of one host.

On some load/drain samples of the extended smoke, batched had a small local queue while the received position lagged noticeably behind the source head: the next profile must separate the cost of receive/spool fsync from target apply. The exact cause of the intake lag is not proven yet; fsync or the network protocol must not be declared the established cause based only on these metrics. Before the 80M gate, the lag growth on the small setup must be fixed and a separate capacity preflight is needed; the runner is deliberately limited to 1M total rows for now.

### Sequential batch timeout tuning

Series 100 → 250 → 500 ms: one batched target, no competing per-TX target; 8 × 10 000 rows, 16 clients, requested 400 TPS, 60 s of active load, up to 120 s drain; batch limit 4 MiB. Each run starts with a new copy of the data without a backlog. Equal data fill/seed between runs is not required by the user's decision; source/target hashes within each run were checked and matched. This is not a comparison with the earlier dual-target run.

| Timeout, ms | Actual source TPS | Receive records/s, last 30 s | Apply records/s, last 30 s | Approx apply age at end of load, s | Drain after load, s | Batches during load |
|---|---|---|---|---|---|---|
| 100 | 399.23 | 108.42 | 108.69 | 25.39 | 50.76 | 315 |
| 250 | 401.75 | 141.39 | 140.55 | 23.41 | 44.21 | 174 |
| 500 | 401.96 | 173.91 | 175.15 | 20.06 | 34.71 | 100 |

All three targets caught up with the source during the drain; all servers exited with code 0. The local queue at the end of the load was 31 / 77 / 111 records; the main lag was already before the durable received cursor. Approx apply age in the second half of the load grew by 0.734 / 0.641 / 0.575 s/s respectively. Increasing the timeout improved the observed convergence and cut the drain by about 32% for 500 ms against 100 ms, but **no run held 400 TPS without lag growth**. This is one sequential run per setting, not statistical proof of a universal optimum. Source timestamp resolution is one second; source/target run on one host.

In the run summaries `steady_second_half` contains the computed record rate and the linear slope of event age, `load_end_metrics` a snapshot after the generator finished, `catchup_after_load_seconds` the first detected catch-up. Matching initial hashes between runs is not a criterion. A repeat series through a shared SQL fixture was not run, the fixture reuse code was removed. The plugin default stayed 100 ms; 500 ms is a candidate for further load checks, not a confirmation of production readiness.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark.py "$(mktemp -d /tmp/cdc-timeout.XXXXXX)" \
  --batched-only --batch-timeout-ms 500 --tables 8 --rows 10000 \
  --threads 16 --rate 400 --seconds 60 --drain-seconds 120
```

### Timeout check 1 → 2 → 5 seconds

Continuation of the same single-target method: 8 × 10 000 rows, 16 clients, requested 400 TPS, 60 s of load and up to 120 s drain, batch ≤4 MiB. The plugin and server binaries did not change; the initial data fill may differ between runs. Startup timeout/bytes were checked through runtime system variables, source/target ordered-row hashes matched within each run, both servers exited with code 0 in each case.

| Timeout, s | Actual source TPS | Receive records/s, last 30 s | Apply records/s, last 30 s | Approx apply age at end of load, s | Drain, s | Batches during load | Apply age growth, s/s |
|---|---|---|---|---|---|---|---|
| 1 | 401.98 | 160.31 | 159.38 | 23.04 | 40.57 | 54 | +0.610 |
| 2 | 401.99 | 162.81 | 160.55 | 31.96 | 62.87 | 28 | +0.579 |
| 5 | 401.99 | 178.24 | 209.91 | 24.06 | 53.79 | 11 | +0.533 |

**5 s did not remove the growing lag.** In all cases the slope stays positive, and the receive rate is far below the source rate. For 5 s, at the end of the load received=15 466, applied=14 871 with 24 123 source transactions: the local queue was 595 records, and another 8 657 source transactions had not reached the durable received cursor. The last input batch was 765 records / 1 413 257 payload bytes; it did not reach the 4 MiB limit. The total time of Apply calls during the active load was about 1.24 s; this is not a profile of the whole applier thread and does not include spool reads/waits.

By observed drain, the best result among all six settings is still 500 ms (34.71 s), but single sequential runs with different data fills and a shared disk system do not prove a universal optimum. A linear extrapolation from timeout size to throughput was not confirmed. Further increasing the timeout without a receive/spool profile is not justified. The plugin default did not change.

### Isolating receive/spool: applying temporarily turned off

Diagnostic run: one target, 8 × 10 000 rows, 16 clients, requested 400 TPS, 60 s of load; runtime batch timeout 1000 ms, batch ≤4 MiB. A temporary build of `cdc/plugin.cc` switched the applier loop to `CAPTURE_ONLY` before reading the spool for applying: BINLOG/SQL apply, checkpoint update, queue reads by the applier and GC were not run. The reader, `Spool::Append` and its fsync in `cdc/spool.cc` stayed unchanged. With the applier off, the timeout no longer sets the apply period; this is a capture-only measurement with the same configuration, not fsync batching to one second.

| Metric | Normal apply, timeout 1 s | Capture-only, timeout 1 s |
|---|---|---|
| Actual source TPS | 401.98 | 401.96 |
| Durable receive records/s, last 30 s | 160.31 | 161.58 |
| Source transactions total | 24 123 | 24 123 |
| Received by the end of the load | 15 295 | 16 061 |
| Approx received event age at end of load | 23.04 s | 20.63 s |
| Applied by the end of the load | 15 129 | 0 |
| Apply calls | 54 | 0 |

Capture-only receive age in the second half of the load grew by about +0.626 s/s; receiving could not keep up with the source even without target apply. After the generator stopped, the durable received cursor caught up with the source head in 28.05 s. This is the receive drain time; it cannot be compared directly with the apply drain of the normal mode.

After the servers stopped, a separate utility reopened the spool, checked the CRC and continuity of all 24 123 records and the final coordinates `source-bin.000001:51997964`; physical retained bytes=46 134 742. `applied=0`, `apply_calls=0`, the checkpoint stayed `0 / source-bin.000001:1333`, the hashes of the target user tables did not change relative to the bootstrap. Both servers exited with code 0.

**Conclusion:** the limit reproduces in the source dump/TLS/client receive/durable spool section and does not need target application. Which stage inside this section dominates is not measured yet; fsync cannot be blamed based on this run alone. The difference in receive rate 160.31 → 161.58 shows no significant speedup after removing the applier on this setup.

The runner supports `--plugin /path/to/ha_duckdb.so --capture-only --batched-only`: the flag itself does not turn off code, but checks the sentinel, the absence of applying, an unchanged target and catch-up of exactly the received cursor. The normal source and `build/ha_duckdb.so` were restored before the measurement; after the experiment the normal build passed 72 end-to-end checks. No permanent capture-only bypass is left in production code.

### Diagnostic step 1: capture-only without per-transaction fsync

The next step: the same capture-only bypass plus removal of only `Sync(s.active.value)` after the header/body writes in `Spool::Append` (`cdc/spool.cc`). File writes, CRC, memory index, metrics and startup/segment/directory sync were kept. This is a **non-durable buffered capture**: the field named received in the diagnostic samples does not mean a durable prefix. The plugin and the benchmark mark the mode `CAPTURE_ONLY_NO_TX_SYNC` / `received_durability=buffered-no-transaction-fsync`. Checkpoint and applied do not advance.

The conditions are the same: one target, 8 × 10 000 rows, 16 clients, 60 s of load at requested 400 TPS, timeout 1000 ms. The source produced 24 123 transactions / 401.97 TPS. In the last 30 s buffered receive was **400.78 records/s** instead of **161.58 records/s** in the durable capture-only baseline. Approx received event age in this window stayed around 1.01 s (max 1.05 s), slope −0.004 s/s instead of +0.626 s/s. After the generator finished, the observed event age was 0.43 s; all 24 123 records had already been received, the first catch-up sample was recorded after 0.19 s instead of 28.05 s in the baseline.

At the end of the load `apply_calls=0`, `applied=0`, checkpoint `0 / source-bin.000001:1333`, target hashes equal to the bootstrap. Both servers exited with code 0. Keeping data on power loss was not checked by this test and is not guaranteed: a successful close and reading the page cache do not replace fsync.

**Conclusion:** removing the per-transaction fsync in this run lifted the intake limit at 400 TPS. This is a strong indication of the cost of storage synchronization/waiting, not proof of production-ready durable throughput. The next practical candidate is group fsync with the durable cursor published only after a successful sync.

The normal `cdc/plugin.cc`, `cdc/spool.cc` and `build/ha_duckdb.so` were restored before the load started: all three SHA256 matched the originals, `duckdb_cdc_spool_test` passed. No fsync bypass is left in the normal build. Only the check flag `--capture-no-fsync` was added to the runner; it does not change plugin behavior and requires the matching sentinel of the diagnostic build.

### Group durable fsync: implementation and one load run

In the confirmed step a real group fsync was implemented, not semisync and not turning off durability. The startup settings `duckdb_cdc_spool_group_timeout_ms=1000` (range 1..60000 ms) and `duckdb_cdc_spool_group_bytes=4194304` (1024..64 MiB) are independent of the target `batch_timeout_ms`/`batch_bytes`. Whole source transactions accumulate in RAM; the byte budget counts framed bytes (48-byte header + filename + payload). One source transaction larger than the group budget is not split and is committed as a separate group. The timeout is the threshold for starting a flush, not a realtime guarantee of sync completion: it is checked between network operations, and connect/read/fsync time can add delay. Stop/OFF syncs the completed RAM tail; an incomplete source transaction is not published.

`Spool::AppendBatch` in `cdc/spool.cc` holds the mutex during write and sync, syncs the old active segment before rotation/close and the last segment before publishing all new entries/sequence. On error, published bytes/sequence do not advance and the instance goes into a failed state. On recovery the valid full prefix is synced before the constructor returns; an incomplete last record is truncated, full CRC corruption stays fail-closed. An interrupted group can recover as a prefix of whole source transactions, not necessarily as a whole.

The reader keeps a separate volatile reconnect cursor together with the live buffer and publishes `received`/pending metrics only after a successful durable append. `buffered_records`/`buffered_bytes` show completed RAM records that are not yet durable and are not part of `pending_records/bytes`. `spool_groups`, `last_spool_group_records/bytes/us` describe successful append groups; bytes include framing, us include mutex/CRC/writes/sync, this is not pure fsync latency. The number of groups is not the exact number of syscalls on rotation. The hot path uses a conservative cached upper bound of the physical spool size; GC can only decrease it, and append increases and refreshes it, so the backpressure check does not take the spool mutex for each source transaction.

Checks: the existing spool test and a new wrapped-fsync test passed, the latter also under ASan/UBSan. Checked: sync/dirsync failure, an unchanged published prefix, blocking the reader until sync (later readers do not block on sync, a record is visible only after it is durable), multi-segment groups, SIGKILL before the final sync, recovery sync failure. The new `cdc_spool_group_integration.py` passed 33 checks: a RAM group is not visible to the applier/checkpoint, SIGKILL before flush and repeat from the durable source cursor, byte/timer thresholds, an oversized whole transaction, flush on Stop and resume. DDL recovery integration 28 pass, main DT 72 pass. The test helper `drain` now checks the source head and the absence of buffered records, rather than wrongly equating received==applied with full catch-up.

**One** workload was run: normal apply on, 8 × 10 000 rows, 16 clients, requested 400 TPS, 60 s of load; group fsync 1 s/4 MiB and target batch 1 s/4 MiB. The source produced **24 123 transactions / 401.98 TPS**. In the second half of the run durable receive = **403.62 records/s**, observed apply = **388.59 records/s**. Approx applied event age varied from about 1.04 to 3.08 s; the linear slope +0.0075 s/s is close to zero on this short window, but is not a guarantee of long-term stability. At the end of the load applied age=2.51 s: 406 records still in RAM, 451 in the durable queue. After the generator finished, the target caught up with the source in **1.36 s**. Result: received=applied=24 123, buffered/pending=0, **56 durable spool groups**, **46 target batches**, source/target full ordered hashes matched. Both servers exited with code 0.

For comparison, the earlier normal apply with per-TX fsync and target batch 1 s showed receive/apply of about 160/159 records/s, applied event age 23.04 s and drain 40.57 s. The new result supports the decision on group fsync, but this is one 60-second smoke on 80 thousand rows, not the full 80M performance gate and not power-loss certification.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark.py "$(mktemp -d /tmp/cdc-group.XXXXXX)" \
  --batched-only --batch-timeout-ms 1000 --spool-group-timeout-ms 1000 \
  --spool-group-bytes 4194304 --tables 8 --rows 10000 --threads 16 \
  --rate 400 --seconds 60 --drain-seconds 120
```

### Confirmed run: 32 clients / 800 TPS / 600 seconds

On a separate request from the user, one longer single-target run was done. The data is the same small scale of 8 × 10 000 rows, normal apply and durable group fsync are on; group/apply timeout 1 s, both byte budgets 4 MiB. Requested rate=800 TPS, threads=32, active load=600 s, drain limit=120 s. In the runner only the explicitly requested client/rate limits were raised to 32/800; the limits of 1M total rows, 600 s and the watchdog of 10 GiB disk / 2 GiB MemAvailable were kept. The plugin/server binaries were not rebuilt for this step.

The source ran **480 924 transactions**, actual rate **801.52 TPS**: 0 reads, 1 923 696 writes, 961 848 BEGIN/COMMIT statements. In the second half of the load (301 samples over the last 300 s) durable receive = **802.80 records/s**, observed apply = **805.49 records/s**. Approx received event age: window start/end 1.01/1.04 s, max 2.07 s, slope −0.000336 s/s. Approx applied event age: start/end 3.01/2.04 s, max **3.13 s**, slope **−0.000210 s/s**. No measurable lag accumulation was found in this interval; the fluctuations match two independent batch timers and the one-second resolution of the source timestamp.

Snapshot after the generator stopped: applied age=2.82 s, buffered=846 records, durable pending=958, received=480 078, applied=479 120. After **1.42 s** the target reached the final source coordinates. Result: received=applied=480 924, buffered/pending=0, **560 durable spool groups**, **390 target batches**, no DT errors. The full ordered-row hashes of source/target matched for all eight tables; both servers exited with code 0.

The conclusion is limited to this setup: 32 clients and about 800 TPS for 10 minutes on 80 thousand rows did not cause growing lag. This is not the 80M-row gate, not a maximum capacity test and not a guarantee of 800 TPS when scanning large DuckDB tables. Source and target share the CPU/disk of one host.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark.py "$(mktemp -d /tmp/cdc-32x800.XXXXXX)" \
  --batched-only --batch-timeout-ms 1000 --spool-group-timeout-ms 1000 \
  --spool-group-bytes 4194304 --tables 8 --rows 10000 --threads 32 \
  --rate 800 --seconds 600 --drain-seconds 120
```

### Run 64 clients / 1600 TPS: lag stable, full check not completed

One load interval was run: 64 clients, requested 1600 TPS, 600 s, 8 × 10 000 rows, the same group/apply 1 s/4 MiB. Only the runner limits were raised to 64/1600; the resource watchdog and row/time caps were kept; binaries and DT settings did not change.

The load part of sysbench finished in **600.0202 s**: **961 387 transactions / 1602.26 TPS**, read=0, write=3 845 550, other=1 922 776, ignored errors=2, reconnects=0. After that the strict runner assertion `write==4*transactions && other==2*transactions` ended the program with an error before drain/hash verification. So the run is recorded with status **fail**. The codes of the two ignored errors are missing from the saved report; they cannot be taken as proven deadlocks.

Offline analysis of the same 602 load samples (without a new run) gave, for the last ~300 s:

| Metric | Receive | Apply |
|---|---|---|
| Observed records/s | 1605.40 | 1598.20 |
| Event age at window start | 1.32 s | 1.32 s |
| Event age at window end | 0.32 s | 2.32 s |
| Max event age, last 300 s | 1.43 s | 3.37 s |
| Max event age, all load samples | 1.47 s | 3.42 s |
| Linear slope of age | +0.000021 s/s | −0.000210 s/s |

The load samples show no lag accumulation; source and target moved to `source-bin.000002` without a DT ERROR. Reading the headers of the source binary logs after the bootstrap position confirmed **961 387 GTID/XID**, 1 922 774 UPDATE events and 961 387 DELETE/INSERT events each: the committed workload kept exactly 2 UPDATE + DELETE + INSERT, despite two extra counted sysbench failed/ignored attempts. This is a check of source event counts, not proof of a final target match.

**A separate shutdown defect was found.** During cleanup the target ended with SIGSEGV (exit −11), the source with exit 0. `batched.err` shows the start of a normal shutdown and the end of InnoDB shutdown, then `plugin_lock` → opening the optimizer statistics tables → local SQL service → `Applier::Impl::Apply/Sql` during the checkpoint UPDATE. The stack points to the SQL applier still running while server subsystems are torn down; the exact lifecycle chain and the fix have not been checked yet. On the last load sample received=960 285 and applied=958 103 (spool records include one rotate boundary). The last source XID ends at `source-bin.000002:999084143`.

**Result:** load capacity without lag growth on the small setup was observed, but the whole run is not considered successful: catch-up time and final source/target hashes were **not checked**, a correct shutdown did not pass. No automatic fix or repeat workload was done. Before the next load, the fix of the shutdown lifecycle and correct accounting of ignored attempts in the runner must be confirmed separately.

### Fixing the shutdown crash (separately confirmed step)

The cause in the lifecycle order was confirmed from the server code: `mysql_real_connect_local` in `sql/sql_prepare.cc` creates a private THD and counts it in local_connection_thread_count, but not as an ordinary server_threads client. `close_connections` in `sql/mysqld.cc` deliberately does not wait for these local connections: their owners must end them. Stopping DT only from late deinit allowed the checkpoint SQL to access optimizer statistics/table plugins after teardown had begun.

The fix is minimal and only in the plugin repo: in the existing `quack_pre_shutdown` (`ha_duckdb_quack.cc`), `myduck::cdc::Shutdown()` was added after the unchanged `quack_stop()`. `quack_init` already set this callback in the handlerton, so a separate assignment of a new callback could overwrite the Quack hook or be overwritten by it. `ha_pre_shutdown` in `sql/handler.cc` calls the callback without LOCK_plugin before `clean_up`/`plugin_shutdown` in `mysqld.cc`; the worker can finish the current SQL/rollback, close the local connection and exit before these subsystems are destroyed. The server core was not changed. Repeated late stops stay idempotent; this is not a promise of instant cancellation of arbitrary hung SQL/I/O.

The normal small regression with five checkpoint-table-lock shutdown/restart cycles passed even before the fix and did not reproduce the race reliably. So `cdc_shutdown_order_gdb.py` was added: GDB non-stop pauses only the DT thread at the checkpoint UPDATE while the other threads keep running. SIGTERM is sent to its own isolated target. Before the fix the full InnoDB teardown finished while the worker was still paused, and continuing it reproduced SIGSEGV in `plugin_lock`. After the fix the teardown stays blocked by the DT join; after the worker continues, the server exits with code 0, and restart/resume gives the exact source rows and checkpoint. No fault-injection variables or test pauses were added to production code. The GDB test needs `/usr/bin/gdb`, current libstdc++ symbols and a RelWithDebInfo/Debug build.

`full_teardown_while_paused`: true → false, inferior exit after the fix is 0. Normal active shutdown/restart test: 22 checks pass, five cycles. Latest regression runs: main DT 72 pass, group spool 33 pass, DDL recovery 28 pass. The CDC=OFF build also passed 17 BINLOG gate checks with gamma maturity; the final `build/ha_duckdb.so` was left with CDC=ON.

Additional Quack MTR assertions (`quack_server`, `quack_server_off`, `quack_bridge`) passed; the internal state checker for `quack_bridge` separately reported a change of the mysql.global_priv checksum. So a clean full MTR gate is not claimed by this run, and the cleanup/grant scenario was not changed in this step. Logs: `build/cdc_shutdown_quack_regression/`.

A repeat of 64/1600 and the fix of ignored-attempt accounting in the runner **were not done**. The run keeps status fail and has no final hashes.

### Run 32 clients / 2000 TPS: correctness pass, sustained apply below the load

One isolated run was done on a MariaDB 13.2.2 source/target and the current branch-built plugin: 8 × 10 000 rows, 32 sysbench clients, requested 2000 TPS, 600 s, one batched target, allowlist `cdc_bench.*`, group/apply 1000 ms and 4 MiB. The limits of 1M total rows, 600 s, 64 threads, disk >=10 GiB and MemAvailable >=2 GiB were kept; the runner rate cap was raised only to the requested 2000. The plugin and its defaults were not changed or rebuilt for this experiment.

The runner `mysql-test/duckdb/cdc_benchmark.py` got explicit source/target binary overrides, a `--table-filter` option for all workload tables, a recorded retry policy and a mandatory clean shutdown check. A Lua hook runs ROLLBACK before retrying 1213/1020/1205 and saves the code/thread number, not SQL/password. `parse_workload` from `cdc_benchmark_stats.py` is called in the runner's `main`: without retries it keeps exactly 4 writes/2 control queries per transaction; with retries it requires matching code evidence and a bounded successful prefix of rolled-back attempts. 15 unit tests pass. Invalid accounting no longer aborts drain/hash verification. After the load a separate fence of four UPDATEs in one transaction runs; its XID is found from a short SHOW BINLOG EVENTS range so that an async BINLOG_CHECKPOINT does not cause a false timeout. The fence is not part of the sysbench interval; the source record count includes it and the rotation markers.

Sysbench: **1 201 986 committed events / 600.0134 s / 2003.26 TPS**; read=0, write=4 807 952, other=2 403 982. All **5 retries are 1213 deadlock**, reconnects=0; extra writes=8, extra control=10, accounting valid. Source transaction latency avg 9.02 ms, p95 8.13 ms, max 1270.12 ms — this is source latency, not a DT freshness SLA.

In the second half of the load receive = **2003.29 records/s**, apply = **1800.65 records/s**. Approx received event age 0.93 → 0.93 s, max 1.99 s; applied age **34.93 → 64.93 s**, slope **+0.10159 s/s**. At load end durable pending was **127 867 records / 236 812 660 bytes**, another 238 records in RAM. So steady receive keeps up, but **sustained apply of about 2000 TPS was not reached with this profile**. Status=pass in the original summary means correctness of the full run/drain/hash/shutdown, not absence of lag growth.

After the load, catch-up to the fence took **73.37 s**. Result received=applied=**1 201 989**: sysbench transactions + one fence + two rotations; pending/buffered=0. The full ordered-row SHA256 of source/target matched for all eight tables. Source and target exited with 0, there was no forced shutdown. The old 64/1600 run is still fail/incomplete; this result does not override it.

Offline analysis: 514 of 601 load samples show BATCH_WAIT with a durable backlog; total measured Apply is 102.65 s / 550 calls. In `Run` (`cdc/plugin.cc`) readiness compares only the payload sum with the byte budget, while `Spool::ReadAfter` (`cdc/spool.cc`) limits full serialized records (48-byte header + filename + payload). So even a full set in this workload has payload below 4 MiB and waits for the timeout. This is a confirmed path of extra waiting, not a full CPU/I/O profile and not proof of the result of a future fix.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark_stats_test.py
python3 -B mysql-test/duckdb/cdc_benchmark.py "$(mktemp -d /tmp/cdc-32x2000.XXXXXX)" \
  --source-server /usr/sbin/mariadbd --target-server /usr/sbin/mariadbd \
  --batched-only --table-filter --batch-timeout-ms 1000 --spool-group-timeout-ms 1000 \
  --spool-group-bytes 4194304 --tables 8 --rows 10000 --threads 32 \
  --rate 2000 --seconds 600 --drain-seconds 180
```

### Fixing the wait for a full batch and reuse of the performance setup

Only the readiness guard was fixed (later `Run` asks the same question through `Spool::PendingBytes` and reads records only when the batch will be applied). `Spool::ReadAfter` (`cdc/spool.cc`) takes an optional `bool *full`: under the existing spool mutex it returns true when the serialized-byte budget is reached, on the first oversized record, or when the next durable record no longer fits. For an empty result, a zero budget and an incomplete tail it returns false. The spool format, fsync, checkpoint and source transaction boundaries did not change. `Run` (`cdc/plugin.cc`) uses this snapshot flag instead of comparing payload-only bytes; payload metrics are kept. This avoids the race of a separate Last read after ReadAfter and keeps the timeout for a real incomplete tail.

Unit cases were added in `cdc/spool_test.cc` for exact/under/over budget, oversized first, variable filename framing, EOF/zero budget and reopen. On the old plugin, the regression `cdc_batch_ready_integration.py` reproduced received=20/applied=0/BATCH_WAIT with batch budget 1024 and timeout 60 s. After the fix, 36 checks pass: the first 19 transactions are applied without waiting a minute; the last partial tail stays pending, then replay with timeout 100 ms passes exactly once without reloading the fixture. Spool/group units and Clang ASan/UBSan pass. DML 237 pass, DDL/recovery 341 pass, group spool integration 33 pass.

The runner got `--reuse <previous-artifacts>` with a separate new empty output. Supported: a normal batched-only fixture with a matching profile, a successful old status/clean shutdown and full hashes. Old datadir/spool are used in place; accounts/prepare/schema creation/dump/load are not run. Before enable/workload, both server versions, all source/target hashes against the old final hashes, row counts, the exact checkpoint and an empty DDL journal are checked. The initial P0 binding is kept; the expected record count includes the earlier cumulative sequence, the new workload, the fence and rotations after the baseline checkpoint file. New socket/pid/error-log/summary/samples are separated from the old results. Old summary/samples/reports are not rewritten, but the physical datadir/spool are changed by the new run, so this is not an immutable snapshot/universal restore framework. The reuse-validator unit suite is 7 tests pass; workload stats are 19 tests pass after the fix of zero-affected DML classification described below.

One repeat of the same 32×2000/600s profile was run with group/apply 1s/4MiB and allowlist cdc_bench.*. The reuse preflight confirmed the earlier checkpoint 1201989/source-bin.000003:447793122 and that the new bootstrap hashes match the old final hashes; there was no prepare/dump/load. The data had already been through the previous load, so this is a reused/warmed fixture, not a bit-identical fresh A/B dataset.

The source ran **1 199 410 transactions / 600.0073 s / 1998.99 TPS**. In the second half receive = **2001.77 records/s**, apply = **2002.59 records/s**. Approx applied age **1.57 → 1.66 s**, max **2.65 s**, slope **−0.0000911 s/s**: no lag growth was found in this interval. Load-end durable pending dropped from 127 867 to **2188 records**, drain from 73.37 to **2.643 s**. Result received=applied=**2 401 403** cumulative records, pending/buffered=0; all eight final hashes matched, both server exits=0, there was no forced kill. This confirms processing of about 2000 TPS on this small setup, not maximum/80M-row/production capacity.

Important caveat: the original runner ended with **status=fail** only on the old query accounting, despite successful drain/hash/shutdown. It expected all four DML to be classified as write. The sources of sysbench **1.0.20**, `src/drivers/mysql/drv_mysql.c::mysql_drv_execute`, show WRITE iff affected_rows>0, otherwise OTHER; a zero-change UPDATE on reused data goes to OTHER. Report: write=4 796 193, other=2 400 297, read=0; 9 logged retries, all 1213, reconnects=0. The total number of queries = 6×transactions+30; the explicit retry hook gives 18 extra BEGIN/ROLLBACK and 12 successful DML before rollbacks. The remaining 1459 OTHER are inferred as zero-affected DML given the known workload shape.

The runner's `main` now calls `parse_workload(..., mysql_counters=True)` from `cdc_benchmark_stats.py`: it accounts for this classification, requires the total query count to be conserved, full matching retry evidence, zero reads/reconnects, bounded retry prefixes and at most one no-op non-index UPDATE per attempt. The old strict mode is kept for historical reports. A failing test on the real new counters was added; after the fix **19 parser tests** and **7 reuse tests** pass. This is a fix of MySQL counter semantics, not a relaxation that fits arbitrary numbers to a pass. The model is tied to this id-preserving workload, not to an arbitrary Lua script; the zero-affected count is inferred in aggregate and does not establish the type/number of a specific DML. The check matches https://raw.githubusercontent.com/akopytov/sysbench/1.0.20/src/drivers/mysql/drv_mysql.c ; external sources do not replace the saved report.

No repeat workload was run after the parser fix. The original `summary.json` files with status fail and stdout/stderr are left unchanged; an offline revalidation confirms the counters, bootstrap reuse, cumulative record count, fence, hashes, zero backlog and clean shutdown. The SHA256 of the old baseline summary matches the one recorded before reuse. An automatic pass of the new runner on the repeat load is not claimed by this; the functional/performance conclusions refer to the saved measurements and their offline check.

### Failure-resilience campaign 2026-11-29

The branch-built DT version was checked on installed MariaDB 13.2.2/Linux. All assertions, cleanup, graceful server exit codes and GDB ordering were checked in the per-fixture summaries. Result: **811 integration checks pass**, standalone fault units and Clang ASan/UBSan pass. Performance fixtures were not reused or changed; all servers/faults are own processes on fresh small datadirs.

- `cdc_fault_recovery_integration.py` — **83 pass**: SIGSTOP of the source with read/connect timeouts expiring, target SQL available, rows/checkpoint unchanged; SIGCONT and automatic reconnect without OFF/ON. Two source SIGKILLs with an open uncommitted mixed transaction — after InnoDB recovery the increments are absent and later commits are applied exactly once. Combined target/source SIGKILL with 20 durable transactions and a locked checkpoint: the target comes up first, filtered replay stays gated until source verification; then the source returns and the backlog is recovered without losses/duplicates. The owned source has sync_binlog=1/innodb_flush_log_at_trx_commit=1.
- `cdc_active_shutdown_integration.py` — **22 pass**: five SIGTERM/restart cycles during active checkpoint SQL with a held lock, clean exit and exact rows after resume.
- `cdc_shutdown_order_gdb.py` — **23 pass**: the worker is deterministically stopped by GDB before the checkpoint UPDATE; after SIGTERM the other threads run, there is no full InnoDB teardown before the worker is released; inferior exit-code=0, after restart data/checkpoint match. The check that the target binary exists now respects `CDC_TEST_TARGET_BINARY`, like the actual helper launch; this is the only change to an existing test in the campaign.
- Filtered DML — **237 pass**: active target SIGKILL, atomic projection/checkpoint rollback, replay, invalid filter/case/image fail-closed.
- Filtered DDL/recovery — **341 pass**: prepared/done/unmarked journal crash windows, ambiguous unmarked ALTER keeps ERROR/journal/checkpoint, scope boundaries are not bypassed.
- Group spool integration — **33 pass**: SIGKILL before the RAM-group flush, graceful flush and restart/re-fetch.
- Legacy integration — **72 pass**: target crash, unavailable source/reconnect, TLS/source format rejection, unsupported DDL and unresolved intent.

`duckdb_cdc_spool_test` checks tail truncation recovery, CRC/header/body corruption, missing identity, nonfinal torn segment rejection, capacity/sequence integrity and concurrent access. `duckdb_cdc_spool_group_test`, through a linker-only fsync wrapper, checks EIO file/directory fsync, blocked publication, fail-closed after an I/O error, rotation failures, sequence overflow and SIGKILL before fsync with a repeated sync of the full tail on reopen. No production fault knobs were added and production code was not changed in this step. The only new things are the source/combined fault script and the target-binary prerequisite fix in the GDB test.

Limits of the result: SIGKILL is a process crash, not a power/OS page cache loss. Fsync EIO was injected in a standalone executable, not on a physical drive. Real ENOSPC/short writes, network partition/packet loss and device failure were not modeled; SIGSTOP is a hung source, not a network partition. These are small isolated fixtures of one server/SDK, not a 2000-TPS fault soak, not the 80M-row gate, not a cross-version matrix and not HA/production certification.

```bash
CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd \
  python3 -B mysql-test/duckdb/cdc_fault_recovery_integration.py
```

### History of the deferred lifecycle separation of DuckDB and DT

This design section is closed by the split implementation `2.0.2`: the current early stop runs through a plugin-manager pin and a versioned StopAndJoin (`duckdb_stop_cdc()` in `duckdb_plugin_api.cc`), not a direct bundled link or registration of an optional callback. The discussion before the implementation is kept below; it is not the current work plan.

By the user's decision the current deinit and early shutdown are left unchanged for now. `duckdb_deinit_func` in `ha_duckdb.cc` calls `cdc::Shutdown()`, `quack_stop()` and `DuckdbManager::Cleanup()`; DT's own `cdc::Deinit` in `cdc/plugin.cc` also stops the worker and releases the plugin reference to DuckDB. The early DT call from `quack_pre_shutdown` in `ha_duckdb_quack.cc` is kept so as not to bring back the reproduced shutdown race.

DuckDB and DT are planned to be shipped separately. The direct DT calls from the engine/Quack lifecycle are a temporary link to be removed in a separate agreed step. An interface for registering an optional callback was discussed: DuckDB stores a pointer, DT registers its stop at init and removes the registration at deinit. This is a proposal, not an implemented mechanism. Registration/removal must be synchronized with the call so that the DT module is not unloaded while the callback runs; a single atomic pointer is not enough.

An alternative to explicit callback registration is discovering DT through the plugin manager in the early DuckDB pre-shutdown. The proposal is to get a temporary plugin reference to `DUCKDB_CDC`, find a versioned exported Stop interface through the handle of its loaded module and call a cooperative stop/join, holding the reference until it returns. DuckDB then needs no permanent pointer to a DT callback; the final deinit stays the responsibility of DT itself and the plugin manager. This is a design option, not an implemented path. In the current server, lookup by name is done by `plugin_lock_by_name` in `sql/sql_plugin.cc`; it takes the plugin state into account, but does not guarantee DT availability in every shutdown phase. The implementation must check allowed states, absence of DT, the race with UNINSTALL/deinit and the reference order, without creating a permanent mutual DuckDB↔DT dependency. A failed lookup cannot be taken as proof that the DT worker has already stopped. The plugin manager by itself does not provide a standard daemon Stop; the stop interface still has to be defined. Calling another plugin's deinit directly is not allowed: it bypasses state management and cleanup of the plugin manager. Getting the module handle uses the private SDK; dynamic interface lookup and its ABI need a separate check when DT is moved into its own `.so`.

Calling such a callback only from the late DuckDB deinit does not replace the early stop: by plugin deinit MariaDB has already released part of the shared SQL infrastructure. In the later separation, the early DT stop/join, DT's own idempotent deinit and the correct lifetime of the callback/reference to the engine must be kept. The final early notification mechanism and moving out a separate `.so` are not implemented in this step; a server patch is not agreed either.

### Historical initial configuration of the bundled MVP — do not apply to split

This example with `ha_duckdb.so` is kept as part of the baseline before the separation. For the current `duckdb_cdc.so`, STABLE maturity and snapshot workflows, use the [target setup](dt-target-setup.md) and the [manual snapshot](dt-mydumper-snapshot.md).

Connection and spool settings are set at server start. The password is not exposed as an SQL system variable; it should be stored in a protected config file, not on the command line. Example: an additional protected config read after the standard packaged `duckdb.cnf`, which already loads the DuckDB engine and functions. It contains only placeholders and the operator's explicit consent to the experimental DT:

```ini
[mariadbd]
plugin-maturity=gamma
plugin-load-add=DUCKDB_CDC=ha_duckdb.so
duckdb-cdc-enabled=OFF
duckdb-cdc-source-host=oltp-primary
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=cdc
duckdb-cdc-server-id=112405
duckdb-cdc-source-password=REPLACE_IN_PROTECTED_CONFIG
duckdb-cdc-source-tls-ca=/path/to/ca.pem
duckdb-cdc-source-file=SOURCE_SNAPSHOT_BINLOG_FILE
duckdb-cdc-source-position=SOURCE_SNAPSHOT_POSITION
duckdb-cdc-database=app
duckdb-cdc-spool-group-timeout-ms=1000
duckdb-cdc-spool-group-bytes=4194304
```

The hostname must match the source TLS certificate. The source account must have `REPLICATION SLAVE`; the bootstrap is done separately. `duckdb-cdc-server-id` is required when enabling and must be unique among all readers connected to the source. The original `source-file`/`source-position` stay the bootstrap binding: on restart, work continues from the checkpoint, and the starting coordinates do not need to change for a normal resume.

After the bootstrap:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
SELECT * FROM _duckdb_cdc.checkpoints;
```

To stop, set `duckdb_cdc_enabled=OFF` and wait for `Duckdb_cdc_state=STOPPED`. After ERROR, switching OFF/ON retries from the durable checkpoint; an unconfirmed DDL intent is not bypassed this way. Before unloading the engine, first stop and unload `DUCKDB_CDC`.

The goal is to receive the MariaDB binary log over the asynchronous source log protocol, store unapplied events reliably and apply several source transactions in one batch through the existing DeltaAppender on the target MariaDB with `ENGINE=DuckDB`.

Do not change the `BEGIN`/`COMMIT` semantics of the built-in MariaDB applier. The server patch with a group barrier for the built-in applier is a separate mechanism, not an architectural dependency of DT.

## 1. Packaging and MVP limits

Register a separate `MYSQL_DAEMON_PLUGIN` with the working name `duckdb_cdc` in the existing library `ha_duckdb.so`. Put the logic separately, for example in `cdc/`, without mixing it with handler methods.

For the first version do not create a separate executable, a separate network endpoint or external staging tables. A physical split of the `.so` can be considered later if independent distribution is needed.

```text
mariadbd
├── DuckDB storage engine
└── duckdb_cdc — daemon plugin
    ├── upstream reader
    ├── durable spool
    └── batch applier
         ↓ local SQL service
       row injection → DeltaAppender
```

The daemon plugin starts threads inside `mariadbd`, not a separate OS process. A plugin error can potentially affect the whole server.

MVP limits:

- One upstream, one ordered stream and one active writer on the destination.
- `binlog_format=ROW`, `binlog_row_image=FULL`.
- Destination user tables are DuckDB, with PK.
- There are no other writers and no independent DDL on the target tables.
- A limited DDL whitelist; unsupported events block applying without deleting the queue.
- No XA, no automatic source failover and no automatic resnapshot.
- The initial data copy and the matching source position are provided by a separate bootstrap procedure.
- DT is off by default.

## 2. First stage: check the technical setup inside the server

Before implementing the full reader/spool, make a minimal plugin prototype.

### 2.1. Upstream reader

Check the use of the MariaDB Connector/C binary log API inside `mariadbd`:

- Getting raw events through the available `mariadb_rpl_open()` and `mariadb_rpl_fetch()`.
- Reconnect and interrupting a blocking read.
- No conflicts of client symbols with the server and the SQL service.
- Supported versions and formats of the source binary log.

Do not consider the limited SQL service a replacement for a full binary log API. Library compatibility is a separate required result of the stage.

### 2.2. Local applying

Open a dedicated local SQL session through the SQL service and check the scheme:

```text
START TRANSACTION
→ several BINLOG commands with row events
→ checkpoint update
→ COMMIT
```

Source `BEGIN`, XID and GTID are not executed as target transaction boundaries: DT controls them. DDL is passed separately as ordinary SQL.

It must be proven that:

- Several source transactions stay one target transaction.
- Intermediate events and `STMT_END` do not cause a target commit.
- UPDATE/DELETE go into the read-free DeltaAppender without row lookups.
- Several BINLOG commands, table-id reuse and the lifecycle of the TABLE_MAP context are handled correctly.
- Rollback undoes both the data and the checkpoint.
- Ordinary client SELECT/UPDATE do not get the ability of a fake read-free lookup.

### 2.3. Minimal engine adaptation

If the need is confirmed, allow the read-free path only for a correct authorized BINLOG row-injection context. Do not extend it to arbitrary client queries.

Check the insert-only/mixed DeltaAppender transitions and the absence of extra flushes when applying a batch. Do not introduce a new API until the existing entry point is proven insufficient.

**Stage completion criterion:** an integration test of INSERT/UPDATE/DELETE, a PK change and two tables passes commit and rollback inside the daemon plugin. If the path does not fit, first clarify the minimal engine extension instead of building a full agent around an unchecked assumption.

## 3. Plugin lifecycle

`init` checks the configuration, creates the state and starts managed threads. It must not block MariaDB startup for long by connecting to the source.

Applying starts only after DuckDB and the service tables are ready.

On STOP, unload and shutdown:

1. Stop creating new work.
2. Interrupt the upstream read.
3. Finish or roll back the current batch.
4. Close the local SQL session.
5. Finish and join the threads.
6. Release dependencies.

Do not use `pthread_cancel()` for the transactional applier. Do not leave detached threads after the code is unloaded.

DuckDB must not be deinitialized while DT uses it. An explicit hold on the dependency or a coordinated stop is needed. Check the real shutdown order; putting two plugins into one `.so` does not by itself guarantee the correct order.

**Checks:** start without an available upstream, stop during a network wait, stop during a batch, unload/reload of DT and an attempt to unload the engine in use.

## 4. Reader and durable spool

The reader connects to OLTP as an async reader with separate credentials for reading the binary log and a unique `server_id`. It checks the checksum and the supported event types, tracks transaction boundaries, GTID, rotate and format description.

One append-only store of source events contains:

- The source/stream identifier and source coordinates.
- The needed format context.
- Events and integrity control.
- A recoverable index of completed transactions.

Do not create separate persistent files of decoded effects. A batch is a spool range of whole source transactions. The agent does not need to decode row values if stage 2 confirms that raw row events can be passed to MariaDB's standard decoder.

Cursors:

- `received` — a reliably stored completed source transaction.
- `applied` — a checkpoint confirmed by the target store.

The cursor order is defined by the source stream, not by an arbitrary numeric comparison of GTIDs from different domains.

On restart:

1. Check the segments and recognize an unfinished tail.
2. Get the destination checkpoint.
3. Reconcile it with the available spool.
4. Continue reading and applying without gaps.

A segment can be deleted only when all its contents are applied and it is no longer needed to restore context.

When the spool limit is reached, pause reading. Async DT does not stop OLTP automatically: binary log retention on the source must cover the downtime. Losing needed history is an explicit error that requires a new snapshot, not a reason to silently continue.

**Checks:** interrupted write, damaged tail, reconnect, full disk, saving and restoring the format context, restart of the whole server.

## 5. Batch applier

One writer, two main accumulation limits:

- A volume budget.
- A maximum accumulation time.

A batch boundary lies between source transactions. One large source transaction can be passed in parts inside one target SQL transaction, but it is not split into several target commits.

The transfer runs through a dedicated local SQL session with binary logging turned off in the MVP.

Inside one DuckDB transaction:

1. Row effects go into the DeltaAppender in source order.
2. A flush runs.
3. The checkpoint is saved.
4. A commit runs.

Do not create a second mandatory deduplication in the agent. Use the PK and the existing DeltaAppender folding. The usefulness of an extra preliminary folding of hot keys should be evaluated separately by measurement.

Take into account:

- The total budget of all appenders of the transaction, not of one table.
- UPDATE can create two effect records.
- An internal Appender flush is not a commit and does not set a hard overall RAM limit.
- The size of SQL commands must take into account the packet limit and base64 expansion.
- Unsupported compressed formats are explicitly rejected until a checked path for handling them exists.

**Checks:** repeated changes of one PK, DELETE → INSERT, PK change, several tables, large values, a large source transaction and the correct direction of effects in a mixed batch.

## 6. Checkpoint and redelivery

One service checkpoint table in DuckDB contains:

- The source stream identifier.
- The applied source position and the needed GTID state.
- The format and schema version.

Data and checkpoint are committed in one DuckDB transaction. Do not store an authoritative applied checkpoint separately in the spool or InnoDB.

After an error, roll back the whole batch. After a lost acknowledgment, reread the checkpoint and rebuild the remaining range from the spool. A separate persistent history of receipts for each batch is not needed in the MVP.

Crash tests:

- Before commit.
- During commit.
- After commit before the acknowledgment is received.
- After the acknowledgment before spool deletion.
- DT restart and target server restart.

**Criterion:** no lost effects and no repeated change of an already applied prefix with the given durability settings.

## 7. DDL coordinator

DDL is a separate ordered barrier:

```text
finish the preceding DML
→ save the DDL intent
→ run the DDL through MariaDB
→ check both catalogs
→ confirm the DDL checkpoint
→ continue DML
```

Initial whitelist:

- CREATE/DROP TABLE.
- RENAME TABLE.
- TRUNCATE.
- Limited ADD/DROP COLUMN.

For each statement, separately define the supported options and the rules for rerun and recovery. Arbitrary ALTER, generated columns, partitioning and other unsupported constructs block the stream.

Check both metadata layers — MariaDB and DuckDB. Do not consider DDL and checkpoint atomic just because the DML checkpoint is atomic. In an ambiguous state after a crash, applying stays stopped and the following events are kept in the spool.

Do not build a full independent catalog of future schemas: processing follows the DDL barrier, and then the current schema is updated. The historical schema must not be replaced with the source's current `SHOW CREATE TABLE` when there is a lag.

The plugin's local SQL session is trusted. So explicitly limit the allowed databases and operations; do not pass an arbitrary upstream QUERY without a check. The MariaDB SQL layer does the processing, but the policy of choosing DuckDB and of which DDL is allowed stays the responsibility of DT.

**Checks:** data before/after DDL, restart between execution and confirmation, redelivery, schema change between batches, unsupported DDL with the backlog kept.

## 8. Bootstrap and management

Use a separate checked snapshot → source position procedure. Forbid DDL during the bootstrap. Whether DML can continue and the tail can be kept in the spool depends on a correct consistent snapshot procedure.

Provide the plugin's own system/status variables:

- Enabled and the current state.
- Upstream and spool settings.
- Received/applied positions.
- Receive/apply lag.
- Unapplied bytes and transactions.
- Batch size and flush/commit time.
- The last blocking error.

In the MVP, change connection settings only in the stopped state. Do not print credentials to logs.

DT is not a built-in MariaDB channel. Do not plan integration with `SHOW SLAVE STATUS`.

## 9. Correctness and performance checks

Plugin-specific checks:

- MariaDB starts when the upstream is unavailable.
- A blocking read and the current batch stop correctly.
- DuckDB is not unloaded while DT uses it.
- Unload/reload of DT leaves no threads, connections or open transactions.
- Normal shutdown and crash recovery keep the needed spool/checkpoint data.
- A handled DT error does not interrupt other SQL sessions.

Compare on the same data:

1. The built-in MariaDB applier with a group barrier.
2. DT with one source transaction per target commit.
3. DT with batching.

First run small tests with a full data comparison. Then use the original scale of MDEV-42299: eight tables of ten million rows, sixteen sysbench clients, two UPDATEs, one DELETE and one INSERT per transaction.

Run TPS steps with an empty backlog before each step. Measure the sustained change of lag while OLTP is running, not only the catch-up after it stops. Separately record the size of source group-commit groups, the actual source TPS, apply throughput, backlog and stage durations.

The goal is to check whether 400 TPS is reachable. This is the target result of a measurement, not a performance promise before implementation.

## Final scope of changes

- **DT daemon plugin:** upstream reader, spool, batch applier, checkpoint, DDL coordinator and lifecycle management.
- **DuckDB engine:** minimal adaptation of the safe row-injection path if the need is confirmed, and regression tests.
- **MariaDB core:** do not plan changes for the DT path in advance. First prove that the existing daemon plugin, SQL service and BINLOG entry are sufficient.

The first implementation result is a proven atomic path "several source row transactions → one DeltaAppender batch → data + checkpoint" inside the daemon plugin. The implementation of the other components depends on it.
