# CDC apply speed: findings and ideas

Written 2026-12-04. One research session: reading the code, reading the DuckDB source, six research agents, and small experiments on a standalone DuckDB and on the spool and event code. The file is meant to be enough to analyse each idea without the session.

## 0. How to read this file

All project code was read on the branch `origin/cdc-apply-speed` at commit `3123ea8` (the branch with the speed changes), not on `repl`. DuckDB was read and run at tag `v2.0.1`, commit `8d78114e`, which is the commit the submodule pins.

Every statement carries one of these labels:

- **[code]** read in the source; the file and function are named.
- **[measured here]** measured in this session. Conditions are in section 3. These are component measurements on a shared machine, **not** measurements of the replica.
- **[measured, branch docs]** a number from `docs/cdc-apply-speed-changes.md` or `docs/cdc-ideas-not-adopted.md` on the branch.
- **[source]** a statement from an external document found by an agent; links are in section 13.
- **[estimate]** arithmetic from the facts above.
- **[hypothesis]** an expectation that an experiment must confirm.

The plugin itself was not built or run. No change was made to any source file.

This file is the research as it was written. What was implemented from it, and the measurements made afterwards, are in `docs/cdc-speed-plan.md`; where the two differ, the plan is newer.

The one-off scripts of the research experiments were not kept. What is kept in `mysql-test/duckdb/speed-bench/` is `front.cc` (the receive and apply-front code of section 3.8), `drain.py` (replica backlog and live runs), and `walbench.cc` and `walreplay.cc` with the patch of idea P1.


### The short version

Three things carry most of the possible gain and cost nothing in what the replica promises (same atomic flush, same durability, same freshness, same read speed):

1. **DuckDB writes one log record per touched 2,048-row vector for deletes, and each record costs about 1.8 microseconds.** That is about two thirds of the commit, the largest flush phase. Writing the same row ids in a few records took 0.26 ms against 11.6 ms. Needs a small DuckDB patch (idea P1).
2. **The serial code in front of the decode workers costs about 6.4 microseconds per transaction** (spool read plus event decoding with table filtering on), which by itself caps one thread near 156k tx/s. The spool write on the reader costs 3.5 more. Most of it is system calls, a slow CRC, copies and per-transaction allocations (ideas P2, P3).
3. **Every flush scans the key column of every touched table, whatever the batch size.** At the live batch size this scan is over half of the flush time and about 3.5 CPU cores. A key-to-row-id locator removes it; its only cost is memory (idea P5).

A fourth item is a plain bug-like waste in live mode: the apply loop re-reads the pending batch from the spool on every source transaction (idea P2).

A fifth, found on a second look: the serial front and the parallel decode never run at the same time. The apply thread reads and splits a batch, then waits for the workers, then starts on the next batch (idea P9). Together with item 2 this fits the 120k tx/s seen on fresh tables.

## 1. The pipeline as it is on the branch

Terms:

- **Flush**: the committer's transaction that moves staged rows into the target tables and writes the position.
- **Vector**: DuckDB's unit of 2,048 consecutive rows. A **row group** is 60 vectors (122,880 rows).
- **Dead row**: a row marked deleted but still stored.
- **K**: number of distinct keys one flush changes in one table.

### 1.1 Receive (one reader thread)

`Run()` in `cdc/plugin.cc` starts a reader thread. **[code]**

1. `Reader::Next()` (`cdc/reader.cc`) calls Connector/C `mariadb_rpl_fetch` with checksum verification on. `DecodeEvent()` copies the event into `RawEvent.bytes`.
2. The reader appends events to a `transaction` string. Every transaction starts as a copy of the current format description event (`transaction = format`).
3. At the end of a transaction, `append()` puts the record into `receive_group`, takes the statistics mutex, and calls `wake.notify_all()`.
4. `flush_group()` runs when the group reaches `spool_group_bytes` (default 4 MiB) or `spool_group_timeout_ms` (default 1000 ms). It calls `Spool::AppendBatch()` on the reader thread.
5. `AppendBatch()` (`cdc/spool.cc`) takes the spool mutex and, per record, builds `file + payload`, computes two CRC32 values, and calls `write()` twice (header, body). Then one `fsync`. The mutex is held until after the `fsync`.

### 1.2 Apply front (the thread that runs `Run()`)

1. `spool.ReadAfter(applier.Staged().sequence, batch_bytes, &batch_full)` reads up to `batch_bytes` (default 4 MiB, recommended 32 MiB) under the spool mutex. Per record: two `pread()` calls, two CRC32 checks, two `substr` copies.
2. If the batch is not full and `batch_timeout_ms` (default 100, recommended 200) has not passed, the records are dropped and the loop calls `Pause(10)`.
3. Otherwise `Applier::Apply()` (`cdc/applier.cc`) runs `DecodeEffects()` on every record (`cdc/events.cc`): one `substr` per event, another CRC32 per event when table filtering is on, and concatenation of row events into `statements`.
4. `ApplyStaged()` splits the batch into `inject_workers` slices by bytes and calls `NativeBatch::Prepare()` (`runtime/cdc_native_stage.cc`) on the whole batch.

### 1.3 Decode (several worker threads)

`NativeBatch::Inject()` per worker **[code]**:

- opens a new DuckDB connection;
- for each table runs `CREATE TABLE IF NOT EXISTS cdc_stage.main.<name> AS SELECT *, ... LIMIT 0` and opens an Appender. The name contains the batch number and the worker number;
- decodes row images into a `DataChunk` row by row (`Sink::Emit`) and appends chunks;
- an update whose key did not change stages one row; a delete or a key change stages a marker row with only the key.

Supported column types: integers, FLOAT, DOUBLE, and VARCHAR/CHAR/TEXT in UTF-8 or ASCII. If any table in the batch has another type, `Prepare()` returns false and **the whole batch** goes through BINLOG statements.

### 1.4 Flush (one committer thread)

`Launch()` in `cdc/applier.cc` submits to the committer **[code]**:

    BEGIN
    DELETE FROM _duckdb_cdc.checkpoints WHERE stream = ...
    INSERT INTO _duckdb_cdc.checkpoints VALUES (...)
    COMMIT

`COMMIT` reaches `flush_appenders()` in `runtime/duckdb_context.h`, which calls `CdcStage::Merge()` in `runtime/delta_appender.cc`. For each table in turn (alphabetical order, a `std::map`), on one connection:

    DELETE FROM t WHERE (pk) IN (SELECT pk FROM (<UNION ALL of stage tables>) GROUP BY pk)
    INSERT INTO t SELECT cols FROM (<UNION ALL of stage tables>)
      QUALIFY ROW_NUMBER() OVER (PARTITION BY pk ORDER BY batch_no DESC, row_no DESC) = 1
      AND NOT delete_flag

Then DuckDB commits. Still on the committer thread, `CdcStage::Clear()` drops every stage table, one statement each, on a new connection. During an online compaction it first calls `RetainStageKeys()`, which runs two more statements per stage table of the table being compacted.

With `duckdb_cdc_apply_accumulate`, batches staged while the committer is busy are merged in one flush. The number of stage tables in the UNION ALL is then workers times batches.

### 1.5 Checkpoint and compaction (background thread)

`runtime/cdc_checkpointer.cc` **[code]**: when the DuckDB log reaches `duckdb_cdc_checkpoint_wal_bytes`, a holder connection opens a transaction and inserts a row into `main.cdc_checkpoint_holder`, another connection runs `CHECKPOINT`, and the holder rolls back. Compaction copies one table and swaps it in, either between flushes or online from a pinned snapshot.

## 2. What the branch already measured

All **[measured, branch docs]**, mostly single runs.

- Live: about 40k tx/s, limited by the source. Backlog on fresh tables: about 120k tx/s. Sustained with dead rows: 52-63k tx/s.
- At the ceiling the server used about 362 % of 800 % CPU and no thread was at 100 %.
- The committer spent 40-50 % of its time flushing and 25-40 % committing.
- Standalone DuckDB, one flush of 61k transactions (about 23k keys in each of 8 tables of 10M live and about 2.6M dead rows, 8 threads): DELETE 109 ms, INSERT 66 ms, COMMIT 149 ms.
- DuckDB's own delete of 183k rows by sorted row id through the storage interface: about 20 ms.
- A PRIMARY KEY made inserts 4-5 times slower and did not speed up the delete.
- Deleting through a key-to-row-id map gave no gain at the ceiling (58.0k against 56.9k tx/s, one run). The docs attribute this to work around the delete: a no-op delete to take locks, a key-list query, map lookups, and a 55 ms read-back of new row ids after each commit.
- CPU per applied transaction: about 58 microseconds at the ceiling, about 31 on fresh tables.

## 3. Measurements made in this session

### 3.1 Conditions

- DuckDB 2.0.1 from the Python wheel; `pragma_version()` reports source id `8d78114e90`, the pinned commit.
- This machine: 16 CPUs, shared, load average 2-7 during the runs. Database files on tmpfs, so **a sync costs nothing here**; real disks add sync time to every commit.
- `threads = 8`, FSST disabled, `checkpoint_threshold` 64 GB (no automatic checkpoints).
- One sysbench-shaped table (`id INT, k INT, c VARCHAR` of 119 characters, `pad VARCHAR` of 59), no index, 10M live rows plus 2.53M dead rows from 110 earlier flushes, 102 row groups. Keys uniformly random.
- Stage: 4 tables in an attached in-memory database, with the same two statements as `CdcStage::Merge`. K distinct keys plus K/3 delete markers.
- Each figure is the median of 6 flushes after 2 warm-up flushes, unless stated. Medians and minimums were within about 10 % of each other.
- **One table.** A flush of 8 tables is 8 of these in sequence. Multiplied by 8, the baseline gives DELETE 106, INSERT 44, COMMIT 134 ms, close to the branch's 109, 66, 149.
- Python client overhead (tens of microseconds per statement) is included.

Script: `run.py` after `build.py`.

### 3.2 One flush of one table, K = 23,000

| Variant | DELETE ms (CPU ms) | INSERT ms (CPU ms) | COMMIT ms | Log MB |
|---|---|---|---|---|
| As on the branch | 13.2 (84) | 5.5 (17) | 16.7 | 4.92 |
| DELETE without `GROUP BY` | 12.7 (86) | 5.3 (17) | 16.4 | 4.92 |
| `preserve_insertion_order = false` | 12.6 (86) | 5.7 (18) | 16.7 | 4.92 |
| Winners already chosen, one stage table, plain INSERT | 12.4 (85) | 4.3 (4.4) | 16.3 | 4.92 |
| 40 stage tables instead of 4 | 15.3 (94) | 10.2 (29) | 16.5 | 4.92 |
| Same inserts, no deletes in the transaction | 0.2 | 5.7 (18) | 4.0 | 4.46 |
| `NO_WAL_WRITES` | 13.5 (90) | 5.6 (19) | 2.9 | 0 |
| `NO_WAL_WRITES` and plain INSERT | 11.8 (81) | 3.8 (3.9) | 3.0 | 0 |
| 4 threads | 18.4 (68) | 5.7 | 16.0 | 4.92 |
| 2 threads | 33.4 (66) | 7.9 | 15.8 | 4.92 |
| 1 thread | 64.2 (64) | 11.6 | 16.0 | 4.92 |

What this shows:

- The deletes add 12.7 ms to the commit (16.7 against 4.0) while adding only 0.46 MB of log. The 23,000 inserted rows cost 4.0 ms.
- Without the log the whole commit is 2.9 ms.
- The window in the INSERT costs 13 ms of CPU and about 1 ms of wall time per table.
- Forty stage tables add about 2 ms to the DELETE and 5 ms to the INSERT per table.
- Removing `GROUP BY` and changing `preserve_insertion_order` do nothing.
- The DELETE is 64 ms of CPU on one thread. Its wall time depends on how many cores are free.

### 3.3 The commit cost of deletes (`delwal.py`)

A transaction that only deletes, 8 repetitions:

| Rows deleted | Where | Commit with log | Commit without log | Log |
|---|---|---|---|---|
| about 22,600 | scattered over about 6,000 vectors | 11.64 ms | 0.60 ms | 459 KB |
| about 17,500 | consecutive row ids (about 12 vectors) | 0.26 ms | 0.12 ms | 141 KB |

So the cost is per log record, about 1.8 microseconds each, not per row and not per byte **[estimate from the table]**.

### 3.4 Flush size (`run.py`, variants `K3k` to `K184k`)

| K | DELETE ms | INSERT ms | COMMIT ms | Log MB | Total microseconds per key |
|---|---|---|---|---|---|
| 3,000 | 13.4 | 3.0 | 6.8 | 0.72 | 7.7 |
| 8,000 | 14.9 | 4.2 | 12.5 | 1.82 | 4.0 |
| 23,000 | 13.8 | 6.4 | 17.4 | 4.92 | 1.6 |
| 92,000 | 15.6 | 19.8 | 32.9 | 18.8 | 0.74 |
| 184,000 | 17.7 | 61.3 | 15.7 | 1.78 | 0.51 |

- The DELETE time does not depend on K. It is the scan of the table.
- The commit follows about 2 microseconds per touched vector plus about 0.2 per row.
- At 184,000 rows the insert takes the bulk path (section 4.1): the log drops to 1.78 MB and the cost moves from the commit into the INSERT.

### 3.5 The scan (`scan2.py`, one thread, 12.5M rows)

| Query | ms |
|---|---|
| `sum(id)`, plain scan of the key column | 23.4 |
| Semi-join on 23k keys, integer keys in a small range (bitmap filter in the scan) | 52.4 |
| Semi-join on 23k keys, keys spread over a range wider than 2^26 (no bitmap filter) | 102.5 |
| The flush DELETE (section 3.2, one thread) | 64.2 |

`EXPLAIN ANALYZE` of the flush statements shows **[measured here]**:

- the DELETE is a SEMI hash join; the scan of the target has `Dynamic Filters: optional: id IN PRF(#0)` and scans all row groups;
- the INSERT runs a real `Window` operator; the window is **not** rewritten into an aggregate.

`count(*)` on the table took 2.4 ms when delete marks were in mask state and 27.2 ms when they were in array state (`scan.py`).

### 3.6 Checkpoint against flush (`ckpt.py`, `convoy.py`)

- One table: a DELETE that started 19 ms after a `CHECKPOINT` took 271 ms; the checkpoint took 292 ms. Normal DELETE: 13-15 ms.
- Eight tables of 1.25M rows, 23k keys per table per flush, a checkpoint with a holder transaction as on the branch:

| Table order in the flush | Checkpoint ms | Flush time lost per checkpoint, ms (3 runs) |
|---|---|---|
| Alphabetical, as on the branch | 382, 689, 778 | 213, 518, 606 |
| Reversed | 470, 538, 521 | 180, 225, 227 |

In alphabetical order each DELETE waited up to 96 ms. Reversed, DELETE waits were under 43 ms but the COMMIT waited up to 265 ms. Three runs each; a direction, not a precise figure.

### 3.7 Statement overheads (`stage.py`, median of 200)

| Statement | Microseconds |
|---|---|
| `CREATE TABLE cdc_stage... AS SELECT ... LIMIT 0` | 375 |
| `DROP TABLE` of a stage table | 148 |
| Planning the flush DELETE, 4 stage tables (`EXPLAIN`) | 1,055 |
| Planning the flush DELETE, 40 stage tables | 3,840 |
| `DELETE FROM t WHERE false` | 195 |

### 3.8 The receive and apply-front code (`front.cc`)

The branch's `cdc/spool.cc`, `cdc/events.cc`, `cdc/table_filter.cc` and `cdc/crc32.h`, compiled with `-O2`, fed 300,000 synthetic sysbench-shaped transactions (two updates, a delete, an insert; 1,840 bytes each, of which 251 are the format description event). Spool on tmpfs.

| Step | Microseconds per transaction |
|---|---|
| `Spool::AppendBatch`, 4 MiB groups | 3.54 |
| `Spool::ReadAfter`, 32 MiB batches | 3.25 |
| `DecodeEffects` with table filtering | 3.13 |
| `DecodeEffects` without table filtering (legacy database mode) | 0.56 |
| Splitting into events only | 0.22 |

| Checksum | GB/s |
|---|---|
| `Crc32` in `cdc/crc32.h` | 2.36 |
| zlib `crc32()` (same polynomial, same result) | 5.38 |
| CRC32C instruction, simple loop | 11.6 |

One wasted `ReadAfter` of an 11 MiB pending batch: 15 ms.

### 3.9 Stage load and table copy (`fresh.py`)

- `INSERT` of 750 rows into an in-memory stage table: 690 microseconds (median of 300). This is the SQL equivalent of what closing an Appender does; almost all of it is fixed cost per statement.
- Copying the test table (10M live rows) with `CREATE TABLE ... AS SELECT`: 3.2 s of CPU on one thread, 2.8 s wall on 8 threads.

### 3.10 Other busy threads next to the flush (`oversub.py`)

The process was restricted to 8 logical CPUs (4 cores, 2 threads each). "Busy other threads" are spinning processes on the same CPUs. One table, K = 23,000, median of 8 flushes, total of DELETE, INSERT and COMMIT.

Flush time relative to 8 DuckDB threads with no other busy threads (38.9 ms = 1.00):

| Busy other threads | DuckDB threads 8 | 7 | 6 | 4 | 3 | 2 |
|---|---|---|---|---|---|---|
| 0 | 1.00 | 0.98 | 1.00 | 1.07 | 1.22 | 1.47 |
| 2 | 1.10 | 1.11 | 1.09 | 1.20 | 1.34 | 1.50 |
| 4 | 1.54 | 1.52 | 1.50 | 1.50 | 1.69 | 2.12 |
| 6 | 2.06 | 2.07 | 2.17 | 2.04 | 2.03 | 2.03 |

- Other busy threads slow the flush by up to a factor of two.
- Lowering DuckDB's thread count from 8 to 7 or 6 did not make the flush itself faster in this test.
- The opposite direction (DuckDB's threads slowing the plugin's own threads) was not measured: the run was stopped before it produced numbers.

## 4. How DuckDB 2.0.1 executes one flush

### 4.1 The commit

`DuckTransactionManager::CommitTransaction()` (`src/transaction/duck_transaction_manager.cpp`) **[code]**:

1. Takes the per-database log lock and holds it until the commit is finished. One writing transaction commits at a time per database file.
2. `LocalStorage::Flush()` per table (`src/storage/local_storage.cpp`). `IsBulkAppend()` is true only if the transaction appended at least one row group to this table and deleted none of its own new rows.
   - Not bulk: every appended row is copied from the transaction's private storage into the table (`AppendToTable`).
   - Bulk: the row groups are moved without a copy (`MergeStorage`). Their blocks were written, compressed, by the insert and synced before any lock (`FlushBulkAppendBlocksAndSync`).
3. `UndoBuffer::WriteToWAL()` (`src/transaction/wal_write_state.cpp`):
   - Inserts, not bulk: `DataTable::WriteToLog()` scans the just-appended rows back out of the table and serializes them.
   - Inserts, bulk: one small record with block pointers.
   - Deletes: `WriteDelete()` writes one record per `DeleteInfo`. There is one `DeleteInfo` per touched vector (`VersionDeleteState::Flush` in `src/storage/table/row_group.cpp`).
4. Commit ids are stamped, then `WriteAheadLog::Flush()` syncs. The sync runs under the log lock and the transaction lock.
5. No group commit in 2.0.1. **[code, agent]**

Why a delete record is expensive **[code]**: `WriteAheadLog::WriteDelete` builds a `WriteAheadLogSerializer` per record. That constructs a `ChecksumWriter` with its own `MemoryStream`, a `BinarySerializer`, and inside `DataChunk::Serialize` a temporary `Vector` of the column type. The record itself is about 75 bytes.

Replay does not depend on one record per vector **[code]**: `WriteAheadLogDeserializer::ReplayDelete` (`src/storage/wal_replay.cpp`) reads a chunk of row ids and calls `storage.Delete` on all of them.

### 4.2 The delete

- `ChunkVectorInfo` (`src/storage/table/chunk_info.cpp`) keeps the delete state of a vector as a constant, a 256-byte bitmask, or an array of 2,048 eight-byte ids (16 KiB). **[code]**
- A delete in a vector that holds a mask first expands it into an array (`DecompressDeleteMask`). A checkpoint folds arrays back into masks for deletes older than every open snapshot. **[code, agent]**
- The DELETE operator is a parallel sink; row ids arrive grouped by vector. **[code]**

### 4.3 Checkpoint and dead rows

- While a checkpoint writes one table it holds that table's lock exclusively. A DELETE on that table and the commit-time append to it wait; such a commit holds the log lock. Confirmed in 3.6. Removed only on DuckDB `main` (PR #25988). **[code, agent, measured here]**
- Dead rows are physically removed only by a full checkpoint, which needs no older snapshot and no live transaction that inserted or deleted. The holder transaction prevents that by design. **[code]**
- A full checkpoint removes dead rows only by merging neighbouring row groups into fewer; with evenly spread deletes that needs more than about 25 % dead rows. **[estimate by the agent from the merge loop]**
- An in-place UPDATE makes the transaction hold the database-wide checkpoint lock until no older snapshot needs it. **[code, agent]**

### 4.4 Options that exist in 2.0.1

- `RECOVERY_MODE NO_WAL_WRITES` at ATTACH: step 3 and the sync are skipped. **[code, measured here]**
- `ROW_GROUP_SIZE` at ATTACH, a multiple of 2,048. **[code]**
- `fsync_mode` (STANDARD, NONE, FULL); NONE is documented as able to corrupt the file after an operating system crash. **[source]**
- Each attached file has its own log, log lock and checkpoint locks; one transaction may write only one attached file. **[code, agent]**
- `QueryAppender`: buffered rows are visible as a table inside a caller-supplied statement, including a DELETE. **[code, agent]**
- Profiler timers `MetricStorageCommitLocalStorageLatency` and `MetricStorageWriteToWALLatency`. **[code]**

## 5. Cost model, with the measurements

For one table with V vectors and R physical rows, and a flush with K keys:

    flush time = scan(R) + per_vector * V_touched + per_row * K + per_table

Measured values for the 12.5M-row test table **[measured here]**:

| Term | Value | What it is |
|---|---|---|
| scan(R) | 13 ms on 8 free cores, 64 ms of CPU | key column of the whole table, every flush |
| per_vector | about 2 microseconds, up to about 12 ms when all 6,100 vectors are touched | one delete log record each |
| per_row | about 0.35 microseconds | INSERT statement plus copy and log at commit |
| per_table | about 2-8 ms | planning two statements; more with many stage tables |

Consequences:

- **Per-key cost falls steeply with flush size** (table 3.4): 7.7 microseconds per key at K = 3,000, 1.6 at 23,000, 0.74 at 92,000.
- **Live mode is the expensive end.** At 40k tx/s with 200 ms batches a flush has about 3,000 keys per table. Eight tables cost about 8 x 23 = 185 ms per flush, so five flushes per second keep the committer about 93 % busy, and the scans alone use about 3.5 cores **[estimate from 3.4]**. The branch's accumulate mode then merges batches, which is what keeps it alive.
- **Both fixed terms can be removed** without touching flush size: per_vector by P1, scan(R) by P5.

The table assumes uniformly random keys. The smoke harness `mysql-test/duckdb/cdc_benchmark.py` passes no `--rand-type`; which distribution the AWS runs used was not checked. With a skewed distribution fewer vectors are touched. **[open]**

## 6. Ideas with no cost to what the replica promises

"No cost" means: the flush stays one atomic transaction with the position, durability is unchanged, data is no staler, and reads are no slower. Engineering effort, a DuckDB patch or memory are stated where they apply.

Ranked by expected effect at the current bottleneck.

### P1. Combine delete log records (DuckDB patch)

- **Fact [measured here]:** deletes scattered over about 6,000 vectors add 11 ms to a commit; a similar number of rows in about 12 vectors adds 0.2 ms. For the 8-table flush that is about 88 of 134 ms of commit, and about 30 % of the whole flush.
- **Cause [code]:** one record per touched vector, each with its own serializer, memory stream, temporary vector and checksum (4.1).
- **Change:** in `WALWriteState::WriteDelete`, append the row ids of consecutive `DeleteInfo` entries of the same table into one chunk of up to 2,048 ids, and write it when it is full, when the table changes, when another record type comes, and at the end. About 6,000 records per table become 12.
- **Why it is safe [code]:** replay already takes a chunk of arbitrary row ids and deletes them all. The log format does not change, so an unpatched DuckDB can replay a log written by a patched one.
- **Expected:** commit of the 8-table flush from about 134 to about 46 ms; in live mode (K = 3,000) from about 54 to about 20 ms **[estimate from 3.3 and 3.4]**.
- **Cost:** the project builds DuckDB without local patches today. This is a patch of a few dozen lines to carry, or an upstream pull request.
- **Check:** `delwal.py` against a patched build; then the replica.

### P2. Stop re-reading the pending batch (live mode)

- **Fact [code]:** `Run()` reads the pending batch at the top of every loop iteration. If it is neither full nor timed out it drops the records and calls `Pause(10)`. `Pause()` waits on `wake`, and the reader calls `wake.notify_all()` after every transaction. So the loop wakes per source transaction and reads, checksums and copies the whole pending batch again. New records appear only when the reader flushes a spool group, so nearly all of these reads return what the previous one returned.
- **Size [measured here]:** one such read of 11 MiB costs 15 ms. The apply thread is therefore fully busy while it "waits", and it holds the spool mutex during each read, so the reader's `AppendBatch` waits behind it.
- **Change:** ask the spool for the pending byte count from its in-memory index; read only when the batch will be applied; notify once per spool group.
- **Cost:** none. Backlog mode never takes this path (the batch is full at once).
- **Check:** apply-thread CPU and wake-ups per second in live mode, before and after.

### P3. The spool and event code: 10 microseconds per transaction that should be about 2

Measured per transaction **[measured here]**: spool write 3.54, spool read 3.25, event decoding with filtering 3.13. The apply thread's 6.4 microseconds cap it near 156k tx/s before `Prepare` and the per-table checks. That is close to the 120k tx/s the branch measured on fresh tables, so this thread, not DuckDB, may be what limits that figure. **[hypothesis]**

Each item names the waste and the change.

1. **Two `write()` and two `pread()` calls per transaction** (`AppendBatch`, `Impl::Decode`). Build one buffer per group and write once; read a segment range once and parse in memory.
2. **CRC at 2.36 GB/s, applied up to four times per byte**: by Connector/C on receive, by `Checksum(event)` in `DecodeSelected`, on spool write, on spool read. zlib's `crc32()` gives the same value at 5.38 GB/s and the CDC build already links zlib, so `cdc/crc32.h` can call it. The check in `DecodeSelected` repeats what the connector verified and the spool protected. The spool's own checksum could use the CRC32C instruction (11.6 GB/s), with a spool format version.
3. **About seven copies of each byte before decoding:** connector buffer, `RawEvent.bytes`, `transaction`, `file + payload` in `AppendBatch`, the file, `body` in `Decode`, `body.substr(file)`, one `substr` per event in `Events()`, `statement += event`. Parse with `std::string_view` over the buffer that was read.
4. **The format description event is stored and parsed per transaction.** It is 251 of 1,840 bytes (14 %) in the test. `SelectedFormat()` parses the version string and checksums a copy for every transaction; `Apply()` calls `FormatKey()` and compares strings per record. Store it once per segment and when it changes; cache the parsed result.
5. **Per-transaction allocations in `DecodeSelected`:** a `std::map` of table maps, a `std::set` of table names, a `substr` of every table-map body. The legacy path without them costs 0.56 against 3.13 microseconds.
6. **The spool mutex is held across `fsync` and across all reads.** Write and sync outside it and publish after the sync; copy the entry list under it and read outside.
7. **The reader stops receiving while it syncs.** `flush_group()` runs on the reader thread. A second thread can write and sync group N while the reader fills group N+1; publication still happens only after the sync.
8. **A directory `fsync` after every segment unlink** in `DiscardThrough`, under the spool mutex. A segment that reappears after a crash is already handled at start (it is before the checkpoint). Segments are 16 MiB, so at 170 MB/s this is about ten extra syncs per second.
9. **The spool index holds a `std::string` segment name per transaction** (30 characters, a heap allocation). Keep a segment number. A backlog of tens of millions of transactions otherwise costs gigabytes.
10. **Per-transaction mutex and notify in the reader** (`append()`): the statistics mutex and `wake.notify_all()`. Use atomics; notify per group.

- **Cost:** none in behaviour. Items 2 (CRC32C), 4 and 9 change the spool format and need a version field.
- **Check:** `front.cc` gives the per-step numbers before and after.

### P4. Choose the winning row in the decoder; no stage tables

- **Today [code, measured here]:** every version of a key is staged into a DuckDB table per worker, table and batch. The INSERT picks the last version with a window over full rows (13 ms of CPU per table per flush). Stage tables cost 375 microseconds to create and 148 to drop, each on a critical thread. The two flush statements are planned on every flush, about 1 ms each with 4 stage tables and 3.8 ms with 40. With 40 stage tables the statements themselves are 7 ms slower per table.
- **Stage cost in the workers [measured here, estimate]:** one stage table costs about 375 microseconds to create and about 690 to load, whatever the row count. With 8 tables that is about 8.5 ms per worker per batch. A 200 ms live batch gives each of 4 workers about 2,000 transactions, so this fixed cost is of the same order as the decoding itself.
- **Change, three parts that replace the same code:**
  1. Each worker keeps a hash map from key to the slot of that key in its output chunk and overwrites the slot when the key comes again. Workers process consecutive slices, so the later worker wins: one pass over the keys only, from the last worker to the first, marks keys already seen as losers.
  2. Workers keep the chunks in memory. The committer appends winners to the target through DuckDB's internal append (`DataTable::LocalAppend`, what `InternalAppender` uses).
  3. The DELETE takes its keys from a `QueryAppender` or a table function with a fixed name, so it is prepared once per table.
- **Expected for the 8-table flush [estimate from 3.2 and 3.7]:** INSERT from about 44 to about 30 ms and from 138 to 35 ms of CPU; no planning (about 16 ms with 4 stage tables, about 60 ms with 40); no drops on the committer; no per-batch creates in the workers.
- **Cost:** uses internal DuckDB interfaces. Online compaction reads changed keys from stage tables (`RetainStageKeys`) and needs them another way.
- **If only a small step is wanted:** drop stage tables on another thread, and replace the two statements per stage table in `RetainStageKeys` (the second one casts every key to text to estimate bytes) by a row count.

### P5. A key-to-row-id locator (costs memory)

- **Fact [measured here]:** the DELETE costs 64 ms of CPU per 12.5M-row table per flush, whatever K is. In live mode that is over half of the flush and about 3.5 cores. With keys outside a 2^26 range it doubles (3.5). It grows linearly with table size.
- **Change:** keep, per table, a map from key to row id. Look up the flush's keys, sort the row ids, and delete through the storage interface.
- **Why the branch's prototype showed no gain, and why that does not settle it:**
  - It was measured only at the ceiling, where K is large and the scan is spread over many keys. The gain is at small K and on large tables.
  - Its overheads are avoidable. The key-list query disappears with P4 (the decoder already has the unique keys). The 55 ms read-back of new row ids disappears if the committer appends the rows itself in a known order: new row ids are the table's next row id plus the position. The delete itself was 20 ms for 183k rows.
- **Memory:** for integer keys in a dense range, an array of 4- or 5-byte row ids indexed by key: about 40-50 MB per 10M rows. Otherwise a hash table, about 16-24 bytes per key.
- **Risks:** a wrong row id is a silent wrong delete. Row ids change at a compaction swap and at a vacuum; the branch document lists the checks and the cases its review found. The map must be rebuilt off the committer thread.
- **Expected [estimate]:** DELETE of the 8-table flush from about 106 ms to about 25 ms at K = 23,000, and to a few milliseconds at K = 3,000.

### P5b. A leaner scan, if the locator is not wanted (no memory, no stale map)

- **Fact [measured here]:** on one thread a plain scan of the key column takes 23 ms, the same scan as a semi-join with the bitmap filter takes 52 ms, and the flush DELETE takes 64 ms. So more than half of the DELETE's CPU is not the reading of the column.
- **Where it goes [code, measured here]:** the plan applies two constant range filters (`id >= min AND id <= max`, taken from the build side) and the dynamic filter in the scan, then a hash join probe, then the delete sink.
- **Change:** do the find in the plugin. Scan only the key column through DuckDB's table scan interface on several threads, test each value against a bitmap (dense integer keys) or a small hash set built from the flush's keys, collect row ids, sort them, and call the storage delete.
- **Expected [hypothesis]:** DELETE CPU per table from about 64 ms to about 30 ms. Still linear in table size, so it helps live mode and large tables less than P5 does.
- **Cost:** uses internal DuckDB interfaces.

### P6. Checkpoint and flush

- **Fact [measured here]:** the committer loses 0.2-0.6 s per checkpoint in the 8-table test; the checkpoint took 0.4-0.8 s on tmpfs. On a disk that limits the checkpoint, the checkpoint takes a larger share of time and so does the loss.
- **Changes:**
  1. Process the tables of a flush in reverse alphabetical order. In the test this cut the loss in two of three runs; the commit still waits. Trivial, but the evidence is thin.
  2. Evaluate a DuckDB build with PR #25988, which removes the table lock.
- **Cost:** none for item 1.

### P7. Skip the delete for keys that cannot exist

- **Today [code]:** `CdcStage::Merge` deletes every staged key, including keys that only have INSERT events.
- **Change:** tag a key "needs delete" unless its first event in the flush is an INSERT. Skip the DELETE for a table with no tagged keys.
- **Why it is correct:** the position commits with the data, so each event is applied once. A row inserted on the source cannot already be in the target.
- **Exception:** catch-up after an initial copy that overlaps the stream needs the current behaviour, behind a switch.
- **Gain:** none for sysbench. For insert-only tables the scan disappears.

### P8. Fall back per table, and decode more types natively

- **Today [code]:** `NativeBatch::Prepare` returns false for the whole batch on the first table it cannot decode. DECIMAL, DATE, DATETIME, TIMESTAMP, TIME, YEAR, ENUM and binary types are not decoded.
- **Change:** decode supported tables natively and send only the others through BINLOG statements; add the missing types.
- **Why it is correct:** keys belong to one table, so tables are independent inside a flush.

### P9. Run the serial front and the decode at the same time, then split the front

- **Today [code]:** `ApplyStaged()` submits the slices to the workers and then waits for all of them (`workers[w]->Wait()`) before it returns. Only then does `Run()` read the next batch and run `DecodeEffects` and `Prepare` on it. So the apply thread and the workers alternate: while the thread reads and splits, the workers are idle; while the workers decode, the thread is idle. Only the committer overlaps with them (`duckdb_cdc_apply_pipeline`).
- **Why it matters [estimate]:** the rate in front of the committer is 1 / (front + decode / workers), not 1 / max(front, decode / workers). With a front of about 7 microseconds per transaction (3.25 + 3.13 measured, plus `Prepare` and the per-table checks) the thread alone allows about 140k tx/s; the measured 120k on fresh tables leaves about 1.3 microseconds for decode divided by workers. The decode itself was not measured here, so this is consistent with the numbers, not proven.
- **Change, step 1:** let the apply thread read and split batch N+1 while the workers decode batch N. One batch of look-ahead is enough.
- **Change, step 2:** cut the batch at transaction boundaries by bytes and let each worker split events, check and decode in one pass. Today `DecodeEffects`, `NativeBatch::Prepare` and the per-table checks each walk every event on the apply thread, and the workers walk them a fourth time. Only DDL and format changes, which end a batch, need the event headers up front.
- **Expected [estimate]:** step 1 alone moves the limit from about 120k to about 140k with today's front, and to whatever P3 makes of the front after that (about 2 microseconds would be about 500k).
- **Cost:** none in behaviour. A staged batch that is ahead of a DDL must be dropped or held, as the committer pipeline already does.

### P10. Smaller items

- `#mdb_trx_no` is always 0 in the native path: 8 bytes per row through every copy. **[code]**
- For an update the before image is fully parsed although only key columns are compared. **[code]**
- `Sink::Emit` switches on the column kind for every value; fixed-width prefixes can be copied by column. **[code]**
- At low load, data waits up to `spool_group_timeout_ms` (1000 ms) plus `batch_timeout_ms`. Flushing a group as soon as the previous sync has finished gives the same durability with less delay. **[code]**
- A source transaction over 64 MiB stops replication (`max_transaction`). A limit, not a speed issue. **[code]**

### 6.1 What the flush would cost after P1, P4 and P5

For the 8-table flush at K = 23,000 **[estimate from section 3; not measured as a whole]**:

| Phase | Now | After |
|---|---|---|
| DELETE | 106 ms | about 25 ms (P5) |
| INSERT | 44 ms | about 30 ms (P4) |
| COMMIT | 134 ms | about 46 ms (P1) |
| Total | 284 ms | about 100 ms |

In live mode (K = 3,000) the same changes take a flush from about 185 ms to about 30 ms.

After that the limit is the serial front and the reader (P2, P3, P9), then the decode workers.

On fresh tables, where the committer is not the limit, P9 and P3 are what raise the rate; P1, P4 and P5 raise the sustained rate.

## 7. Ideas that cost something

Kept so that they are not lost. Each has a price in durability, freshness, read speed or consistency.

| Idea | Measured or expected effect | Price |
|---|---|---|
| `NO_WAL_WRITES` for the replicated tables: the spool is the log | Commit 16.7 to 2.9 ms per table **[measured here]**; half the bytes written | After a crash the database is at the last checkpoint and replays from the spool. Spool discard must follow the checkpointed position; the DDL barrier must force a checkpoint; user tables in the same file lose durability, so a separate file or a dedicated replica is needed. Whether a concurrent checkpoint always holds a position that matches the data is unverified |
| Larger flushes | 7.7 to 0.74 microseconds per key from K = 3,000 to 92,000 **[measured here]** | Data is staler |
| Bulk append path: flushes of at least one row group per table, or a smaller `ROW_GROUP_SIZE` | Log 18.8 MB to 1.78 MB; cost moves from the commit into the INSERT; checkpoints get lighter **[measured here]** | Needs large flushes, or more and smaller row groups for readers |
| Several DuckDB files, one committer each | Commits, syncs and checkpoints in parallel | No transaction across files: readers can see one table ahead of another |
| Do not sync the spool; after a crash refetch from the source from the last good record | The reader never waits for a sync; fewer writes to wait on a slow disk | The source must still hold the binlog since the last synced point; start-up must treat the first bad record as the end of the spool |
| Compress spool groups (LZ4 or zstd) | Fewer spool bytes on a slow disk; an update event carries the unchanged columns twice | CPU on the reader and the apply thread; a loss on a fast disk |
| Apply deletes only at compaction; readers see main plus a delta | Flush cost proportional to the batch | Every read pays an anti-join; SQL Server reports 4.7 s to 16.8 s on a 180M-row scan with 2M buffered keys **[source]** |

## 8. Tried here and found useless

- Removing `GROUP BY` from the DELETE subquery: no change. **[measured here]**
- `preserve_insertion_order = false`: no change at this flush size. **[measured here]**
- `DELETE ... WHERE rowid IN (SELECT rowid FROM t WHERE id IN ...)` in SQL: twice as slow (two scans). **[measured here]**
- `DELETE FROM t WHERE false` costs 0.2 ms; it is not what made the branch's prototype slow. **[measured here]**
- In-place UPDATE or MERGE INTO: blocked by the checkpoint lock (4.3). **[code, agent]**
- PRIMARY KEY: slower inserts, no faster delete. **[measured, branch docs]**
- The public Appender instead of INSERT: it is a buffer plus `INSERT ... SELECT`. **[code, agent]**

## 9. What other systems do

Only what bears on the ideas above.

- **This design is the common one for DuckDB targets.** AliSQL's DuckDB replica, MyDuck Server and pg_duckpipe batch, keep the last change per key, and run an index-free DELETE then INSERT. pg_duckpipe's own report shows the commit as the largest flush phase. **[source]**
- **AliSQL differs in four ways:** the source marks insert-only transactions and the replica skips the delete (P7); a background checkpointer alternates concurrent and full checkpoints; read-only replicas lower durability and rely on idempotent replay (the `NO_WAL_WRITES` row in section 7); updates write only changed columns. It claims about 300,000 rows/s of binlog replay, hardware not given. **[source]**
- **Systems with a key index and delete bitmap** (StarRocks, Doris merge-on-write, PolarDB-IMCI, Pinot, moonlink) are the model for P5. Doris puts the write penalty at 10-50 % and the read gain over merge-on-read at 3-10 times. moonlink's index is an immutable hash-ordered table from key hash to position, merged like an LSM tree. **[source]**
- **Systems that never look up the old row** (ClickHouse ReplacingMergeTree, TiFlash, Iceberg equality deletes) pay at read time: ClickHouse `FINAL` slowed queries 21-550 %; an Iceberg scan took 23 s against 1.1 s with deletion vectors. **[source]**
- **Everyone shrinks the serial publish step.** Doris precomputes lookups in parallel; HANA splits commit into a parallel part, a minimal "make visible" part and an asynchronous part. **[source]**
- **Batch size dominates everywhere.** Doris: 6k rows/s at 0.2 s batches, 125-172k rows/s at 60 s. Vitess: one serial transaction of about 194k source transactions beat 4 parallel workers. **[source]**
- **No published number matches this workload.** Published end-to-end rates top out near 292k row operations/s (Aurora to Redshift, 2023) and 300k rows/s (AliSQL). **[source]**
- **The local spool need not be synced** if the source keeps its binlog: MariaDB and MySQL replicas drop the relay log at start and refetch. **[source]**

## 10. What is probably being missed

- **Sysbench is the easy case for the delete.** Integer keys in a small range get a bitmap filter in the scan; wide keys cost twice the CPU (3.5). Rows are narrow, tables small, every type natively decoded.
- **The live number is taken where per-key cost is highest** (section 5), and with P2 active.
- **The 120k fresh-table figure may be the apply thread, not DuckDB** (P3). **[hypothesis]**
- **"Sustained" was judged on steps shorter than a compaction cycle.** The branch docs saw 30 s steps overstate the limit.
- **Table size.** The scan is linear in rows and was measured at 10M.
- **Many small tables.** Planning alone is about 2 ms per table per flush (3.7).
- **Large source transactions** (the 64 MiB limit), wide rows, composite and string keys, hot keys.
- **Readers.** A long query holds the visibility bound: delete marks stay in array state, and the online compaction's pinned snapshot does the same for minutes.
- **Bytes written per transaction on a slow disk [estimate].** Spool about 1.8 KB (measured for the synthetic transaction), DuckDB log about 0.6 KB, checkpoint about 0.6 KB, compaction about 1.4 KB with the recommended `duckdb_cdc_vacuum_every = 4`. That is about 4.5 KB per transaction, or about 270 MB/s at 60k tx/s. A default gp3 volume gives 125 MB/s, so on such a disk the limit is the disk at under half of the CPU-bound rate. The spool is the largest writer; the format event per transaction is 14 % of it.
- **Thread counts.** A colleague reports that replication falls from about 100k to about 50k tx/s when the cores are overloaded, and that DuckDB had to be limited to 7 threads because it takes all cores. The branch documents do not mention this: `docs/cdc-apply-speed-changes.md` has no thread setting in its recommended settings and no such drop in its results **[checked by a search of the branch's markdown files and commit messages]**. The code fits the mechanism: with `duckdb_max_threads = 0` DuckDB's pool has one thread per core (`runtime/duckdb_manager.cc`), and the reader, the apply thread, the decode workers, the committer, the checkpointer and the compaction copy run next to it. In 3.10 the flush itself was not faster with 7 threads than with 8, so the gain the colleague saw most likely comes from the other side: DuckDB's scan threads take CPU from the single apply thread and the reader, which P3 and P9 identify as the limit on fresh tables **[hypothesis, not measured]**. How many threads to leave **[estimate from the code and section 3, not measured on the replica]**: it is a number of threads, not a percentage of cores. The threads that must never wait for a core are the serial ones: the reader and the apply thread. Their load is rate x cost per transaction: about 3.5-6 microseconds for the reader (3.5 measured for the spool write alone) and about 7 for the apply thread. So

    cores to leave = round up( rate x (reader cost + front cost + decode cost) )

At 100k tx/s that is 0.35-0.6 + 0.7 + decode (not measured), so 2 cores; at 40k tx/s, 1 core. The committer is not counted: it runs DuckDB's work itself. The decode workers alternate with the apply thread today (P9), so they add little. On a 32-core machine the answer is still 2-3 threads, not a share of 32. If that is right, the thread limit belongs in the recommended settings now, and P3, P9 and P5 (no parallel scan at all) make the replica less sensitive to it.
- **Dead-row write volume [estimate].** Reclaiming a dead fraction f by copying a table writes about 1/f rows per reclaimed row; at 25 % the compaction writes four times what the ingest wrote.

## 11. Experiments still needed

| # | Experiment | Decides |
|---|---|---|
| 1 | `delwal.py` and `run.py` on a DuckDB build with P1 | The size of P1 |
| 2 | Live mode before and after P2: apply-thread CPU, wake-ups per second, data age | P2 |
| 3 | `front.cc` after each item of P3 | P3 |
| 4 | Per-thread CPU of the replica at 120k tx/s on fresh tables | Whether the apply thread is the limit there |
| 5 | Off-CPU profile of the committer at the ceiling | How much is lost to the checkpoint lock on the real disk (P6) |
| 6 | One table of 200M and one of 1B rows: DELETE per flush | P5 |
| 7 | The key distribution of the benchmark; `run.py` with the same skew | Section 5 |
| 8 | `NO_WAL_WRITES` on a scratch replica, then kill -9 at random moments and compare table hashes with the source | The first row of section 7 |
| 9 | Decode cost per transaction in the workers, and apply-thread idle time while it waits for them | P9 |
| 11 | Replica rate against `duckdb_max_threads` (cores, cores - 1, cores - 2), with CPU time and wait-for-core time of the apply thread and the reader | The thread-count item in section 10 |
| 10 | Bytes written per transaction by file (spool, log, database) on the benchmark disk | The slow-disk item in section 10 |

## 12. Measuring

### 12.1 What can be trusted on the shared machine (16 CPUs, load 11-19)

Order of trust under contention **[source]**:

1. Exact counts of work per transaction: sync calls, bytes written, log bytes, rows scanned, rows staged.
2. User-space instructions per transaction (`perf stat -e instructions:u`). Blind to waiting; changes with spinning and with timing-dependent batching.
3. CPU time per transaction, per thread role. Not affected by waiting for a core; affected by a busy sibling hyper-thread, cache and frequency.
4. Wall-clock throughput, only as the ratio of paired runs.
5. Tail latency and stops. On this machine they mostly measure the neighbours.

The 160-290 ms spread of the same commit in the branch docs implies about 15-20 % noise **[estimate]**.

The component measurements in section 3 are of types 1-3 plus short wall times on a lightly loaded moment; they were stable to about 10 %.

### 12.2 Experiment design

- **Pairs.** Run A and B in blocks, in random order inside each block, on the same machine; compare the ratio per block. Pairing tightened intervals 5 to 37 times in duet benchmarking; "all A, then all B" reported a 38 % difference between identical systems on replayed EC2 traces. **[source]**
- **How many.** Runs needed grow with the square of the noise: for a ±1 % interval on the median, 1 % noise needs 12 runs, 5 % needs 121, 8 % needs 670 (Maricq et al., 2018). At 15-20 % noise a 5 % change needs roughly 15-50 paired blocks or 140-250 unpaired runs per variant. **[source; last sentence is the agent's estimate]**
- **Fix the number of blocks first.** Do not rerun until the result looks significant. Run A against A once to see how often a false difference appears.
- **Statistics.** Median or Hodges-Lehmann estimate of the per-block log-ratio with a signed-rank, permutation or bootstrap interval. Require both significance and a minimum effect: ClickHouse uses 5 %; DuckDB uses 10 pairs, a 3 % noise band, then 30-100 confirmation pairs and calls 10 % a regression. **[source]**
- **Record the noise with each run:** load average, pressure stall information, per-thread wait for a core (`/proc/<pid>/task/<tid>/schedstat`), CPU steal.

### 12.3 Three tiers

1. **Component benchmarks** on the shared machine, like section 3: the flush statements on a standalone DuckDB file, the spool and event code on recorded or synthetic transactions. Report CPU time and counts.
2. **Replay in the server** on the shared machine: a fixed spool corpus applied onto a fixed starting data directory with `duckdb_cdc_apply_hold`. Report the counts of 12.1.
3. **Timing runs** on AWS only: sustainable rate, data age, stops, recovery time.

### 12.4 Making runs comparable

- **Fixed input.** A recorded, versioned spool corpus per workload. For live behaviour, release it at a fixed rate (`duckdb_cdc_reader_max_tps`) and measure data age from the release time. Replay as fast as possible measures a different regime than paced arrival. **[source]**
- **Fixed start state.** A prepared data directory restored before each run, with a realistic dead-row share. Copy-on-write clones reset fast but add write overhead of their own. **[source]**
- **Steady state.** Warm up until the dead-row share and file size stop moving; the measured window must contain at least two compactions of every table.
- **Limits of isolation without root [source]:** pinning and `setarch -R` are available; keeping other users off the cores, the sibling threads and the cache is not. `io.max` needs root and does not isolate sync calls from other users' filesystem journal. tmpfs makes sync a no-op.

### 12.5 AWS

- Cloud variance figures from 2010-2018 are from the Xen era. Current fixed-performance instances report a range under 5 % (MongoDB), variation of 3 % or less (Callaghan, 2023), and 0.1-0.2 % on Graviton without hyper-threading against up to 20 % on x86 with it for one HPC kernel (2024). **[source]**
- Traps: T-family instances, gp2 burst credits, network token buckets, volumes restored from a snapshot and not yet read once. **[source]**
- Protocol: A and B interleaved on one instance, repeated on 3-5 instances; source, replica and load generator on separate instances. Name the disk: a default gp3 volume is 125 MB/s and 3,000 IOPS.

### 12.6 Definitions

- **Sustainable rate:** the highest paced arrival rate at which backlog does not keep growing. Judge by the slope of the backlog (for example under 1 % of the rate), after a warm-up, over a window that includes compactions. Find by bisection, confirm with one long run. This is the headline number; the drain rate is catch-up capacity. **[source: Karimov et al.; Theodolite]**
- **Data age:** time from source commit to visibility on the replica, sampled every second; report p50, p99 and maximum. `Seconds_Behind_Master`-style gauges are documented as unreliable and binlog timestamps have one-second resolution; a heartbeat row written on the source every 100 ms with a microsecond timestamp is the standard fix. **[source]**
- **Stops:** report at one-second resolution; averages over 10-60 s hide them. Give the longest gap with no applied transaction and percentiles of the per-second rate. **[source]**
- **Efficiency:** CPU microseconds, bytes written and sync calls per transaction; write amplification as device bytes over logical bytes. **[source]**
- **Load:** default sysbench is closed-loop and slows down with the system, which hides lag; `--rate` gives arrivals on a fixed schedule. **[source]**
- Report rows/s and binlog MB/s next to tx/s.

### 12.7 What to keep per run

One record per run: commit of the plugin and of DuckDB, all settings, machine or instance type and disk, corpus id, start-state id, per-second samples (received, applied, pending, committer phase, dead rows, log size), the counts of 12.1, the noise record, DuckDB's storage metrics, and table hashes against the source.

For tracking over time, a threshold on single runs does not work (MongoDB saw up to 99 % false alerts); change-point detection over the series does (Hunter, now Apache Otava). **[source]**

## 13. References

The agents' raw notes were deleted after this file was written; these are the links behind the [source] statements. All six agents were stopped early, so coverage is partial.

DuckDB:

- PR #25988, inserts and deletes while a checkpoint writes their table (on `main` only): https://github.com/duckdb/duckdb/pull/25988
- PR #23631, log group commit (on `main` only): https://github.com/duckdb/duckdb/pull/23631
- PR #24336 and #23964, compact delete metadata (in 2.0.1): https://github.com/duckdb/duckdb/pull/24336 , https://github.com/duckdb/duckdb/pull/23964
- PR #9931, vacuum of partial deletes: https://github.com/duckdb/duckdb/pull/9931
- PR #18829, new row group after checkpoint: https://github.com/duckdb/duckdb/pull/18829
- PR #20918, `auto_checkpoint_skip_wal_threshold`: https://github.com/duckdb/duckdb/pull/20918
- PR #28888, out-of-order updates: https://github.com/duckdb/duckdb/pull/28888
- Issue #28825, a commit that skips the log during an automatic checkpoint: https://github.com/duckdb/duckdb/issues/28825

Replication into DuckDB:

- AliSQL DuckDB wiki and variables: https://github.com/alibaba/AliSQL/blob/master/wiki/duckdb/duckdb-en.md , https://github.com/alibaba/AliSQL/blob/master/wiki/duckdb/duckdb_variables-en.md
- Alibaba, June 2026 (300,000 rows/s): https://www.alibabacloud.com/blog/603217
- MyDuck Server delta controller: https://github.com/apecloud/myduckserver/blob/main/delta/controller.go
- pg_duckpipe benchmark report: https://github.com/relytcloud/pg_duckpipe/blob/main/benchmark/suite/results/report.md
- Mooncake white paper (mirror): https://mooncake.pgsty.com/blog/white-paper/

Other systems:

- ClickHouse update benchmarks (FINAL, patch parts): https://clickhouse.com/blog/updates-in-clickhouse-3-benchmarks
- Doris load best practices and unique key: https://doris.apache.org/docs/4.x/data-operate/import/load-best-practices/ , https://doris.apache.org/docs/4.x/key-features/unique-key/
- Iceberg, equality deletes to deletion vectors: https://iceberg.apache.org/blog/flink-convert-equality-deletes-to-deletion-vectors/
- SQL Server columnstore, delete buffer (Larson et al., VLDB 2015): https://www.vldb.org/pvldb/vol8/p1740-Larson.pdf
- PolarDB-IMCI (SIGMOD 2023): https://arxiv.org/abs/2305.08468
- C5, replicas that always keep up (VLDB 2022): https://arxiv.org/abs/2207.02746
- Krueger et al., fast updates on read-optimized databases (2011): http://www.vldb.org/pvldb/vol5/p061_jenskrueger_vldb2012.pdf
- Aurora to Redshift zero-ETL, 2023: https://aws.amazon.com/blogs/big-data/announcing-zero-etl-integrations-with-aws-databases-and-amazon-redshift/
- Vitess parallel applier benchmark: https://github.com/vitessio/vitess/pull/19535

Measuring:

- Abedi and Brecht, randomized interleaved trials (ICPE 2017): https://cs.uwaterloo.ca/~brecht/papers/icpe-rmit-2017.pdf
- Duet benchmarking (ICPE 2020): https://dl.acm.org/doi/10.1145/3358960.3379132
- Maricq et al., Taming performance variability (OSDI 2018): https://www.usenix.org/system/files/osdi18-maricq.pdf
- Chen and Revels, robust benchmarking in noisy environments: https://arxiv.org/abs/1608.04295
- ClickHouse performance test scripts: https://github.com/ClickHouse/ClickHouse/blob/master/tests/performance/scripts/README.md
- DuckDB regression runner: https://raw.githubusercontent.com/duckdb/duckdb/main/scripts/regression/test_runner.py
- benchstat: https://pkg.go.dev/golang.org/x/perf/cmd/benchstat
- MongoDB, reducing variability on EC2: https://www.mongodb.com/blog/post/reducing-variability-performance-tests-ec2-setup-key-results
- Callaghan, variance in benchmarks on cloud servers (2023): http://smalldatum.blogspot.com/2023/01/variance-in-rocksdb-benchmarks-on-cloud.html
- Graviton and x86 variability (2024): https://arxiv.org/abs/2404.15670
- Apache Otava (Hunter): https://otava.apache.org/
- Karimov et al., benchmarking stream processing systems: https://arxiv.org/html/1802.08496v2
- Theodolite: https://www.theodolite.rocks/running-benchmarks.html
- HATtrick (SIGMOD 2022): https://dl.acm.org/doi/pdf/10.1145/3514221.3526148
- Booking.com, parallel replication benchmarks: https://medium.com/booking-com-infrastructure/evaluating-mysql-parallel-replication-part-3-benchmarks-in-production-db5811058d74

## 14. Open questions

1. Whether the apply thread is what limits the 120k tx/s fresh-table figure.
2. How much committer time the checkpoint lock costs on the benchmark's disk.
3. Which key distribution the benchmark runs used.
4. Whether a checkpoint under `NO_WAL_WRITES` with concurrent commits always holds a position row that matches the data.
5. Whether issue #28825 can occur with the branch's settings. The 16 GiB `duckdb_checkpoint_threshold` should prevent that path; not verified.
6. Whether upstream DuckDB would accept P1, and whether a later release already changes the delete record path.
7. Whether MariaDB row and GTID events carry sub-second timestamps (the metrics agent could not confirm).
